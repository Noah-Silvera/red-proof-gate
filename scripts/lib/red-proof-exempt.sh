# red-proof-exempt.sh — sourced by check-red-proof.sh. The per-file exemption of a green-before spec
# (todo/ideas.md "Red-proof gate", decision 2). A spec that passes on the pre-change tree normally fails the
# whole run; exempt_green_before PATH lets it through only when ALL hold:
#   1. the red commit body has `Red-proof-exempt: <PATH> — <category>: <reason>`, category one of
#      characterization | regression-guard | landed-elsewhere;
#   2. PATH has a coverage-map entry, and the source files it covers do not overlap the non-test files the
#      slice changed (unmapped = never exempt; a spec that exercises changed code is never exempt);
#   3. another spec of the run is proven red AND its coverage overlaps the changed source (so a throwaway
#      failing spec cannot unlock exemptions).
# exempt_red_only PATH is the --red-only variant (characterization only). Both print the accepted reason (return 0) or the refusal reason (return 1). Acceptance appends a
# `red-proof-exempt` line to $RED_PROOF_LEDGER (red-proof-ledger.jsonl beside the verdict log), which the
# owner reviews weekly. Uses the caller's JJ array, RED_BASE_REV, RED_FILE_REV, GREEN_FILE_REV,
# ROOT_DIR_RESOLVED, RED_PROVEN_PATHS, looks_like_test, diff_paths and fileset_quote.

_RPE_CATEGORIES="characterization regression-guard landed-elsewhere"

# _rpe_map_dir — the per-package coverage maps (workspace copy, else the canonical checkout's).
_rpe_map_dir() {
    local d="${RED_PROOF_COVERAGE_MAP_DIR:-$ROOT_DIR_RESOLVED/e2e/results/coverage-test-map}"
    [[ -z "${RED_PROOF_COVERAGE_MAP_DIR:-}" && ! -d "$d" ]] && d=""
    printf '%s' "$d"
}

# _rpe_covered TEST — the source files the map says TEST executes, one per line; returns 1 when no map
# has an entry for TEST.
_rpe_covered() {
    local dir f out found=1
    dir="$(_rpe_map_dir)"
    [[ -d "$dir" ]] || return 1
    for f in "$dir"/*.json; do
        [[ -f "$f" && "$(basename "$f")" != index.json ]] || continue
        out="$(jq -r --arg t "$1" '.entries[$t].files // empty | keys[]' "$f" 2>/dev/null)" || continue
        if jq -e --arg t "$1" '.entries[$t].files != null' "$f" >/dev/null 2>&1; then
            found=0
            [[ -n "$out" ]] && printf '%s\n' "$out"
        fi
    done
    return "$found"
}

# _rpe_trailer PATH — parse the `Red-proof-exempt: <PATH> — <category>: <reason>` line of the red commit body.
# Sets _RPE_SAW (1 = a trailer names PATH), _RPE_CAT and _RPE_REASON (set only for a valid category + reason).
_rpe_trailer() {
    local path="$1" desc line rest cat
    _RPE_SAW=0 _RPE_CAT="" _RPE_REASON=""
    desc="$("${JJ[@]}" log --no-graph -r "$RED_FILE_REV" -T description 2>/dev/null)" || desc=""
    while IFS= read -r line; do
        [[ "$line" == "Red-proof-exempt:"* ]] || continue
        rest="${line#Red-proof-exempt:}"
        rest="${rest#"${rest%%[![:space:]]*}"}"
        [[ "$rest" == "$path "* ]] || continue
        rest="${rest#"$path "}"
        rest="${rest#"${rest%%[![:space:]]*}"}"
        case "$rest" in "— "*) rest="${rest#— }" ;; "- "*) rest="${rest#- }" ;; *) continue ;; esac
        _RPE_SAW=1
        cat="${rest%%:*}"; _RPE_REASON="${rest#*:}"
        _RPE_REASON="${_RPE_REASON#"${_RPE_REASON%%[![:space:]]*}"}"
        if [[ " $_RPE_CATEGORIES " == *" $cat "* && "$rest" == *:* && -n "$_RPE_REASON" ]]; then _RPE_CAT="$cat"; break; fi
    done <<<"$desc"
}

exempt_green_before() {
    local path="$1" reason="" category="" saw_trailer=0 cov changed=() st p c
    _rpe_trailer "$path"
    saw_trailer="$_RPE_SAW" category="$_RPE_CAT" reason="$_RPE_REASON"
    if [[ "$saw_trailer" -eq 0 ]]; then echo "no Red-proof-exempt trailer for $path in the red commit body"; return 1; fi
    if [[ -z "$category" ]]; then echo "unknown category (or empty reason) in the Red-proof-exempt trailer; use one of: $_RPE_CATEGORIES"; return 1; fi

    # Source files the slice changed (non-test files).
    while IFS=$'\t' read -r st p; do
        [[ -n "$p" ]] && ! looks_like_test "$p" && changed+=("$p")
    done < <(diff_paths "$RED_BASE_REV" "$GREEN_FILE_REV" "." "AMD")

    if ! cov="$(_rpe_covered "$path")"; then echo "no coverage-map entry for $path (unmapped specs are never exempt)"; return 1; fi
    for c in "${changed[@]+"${changed[@]}"}"; do
        if grep -qxF -- "$c" <<<"$cov"; then echo "$path covers changed source ($c): it exercises the change and cannot be exempt"; return 1; fi
    done

    local rp rcov ok=0
    for rp in "${RED_PROVEN_PATHS[@]+"${RED_PROVEN_PATHS[@]}"}"; do
        rcov="$(_rpe_covered "$rp" 2>/dev/null)" || continue
        for c in "${changed[@]+"${changed[@]}"}"; do
            if grep -qxF -- "$c" <<<"$rcov"; then ok=1; break 2; fi
        done
    done
    if [[ "${#RED_PROVEN_PATHS[@]}" -eq 0 ]]; then echo "no other spec is proven red in this run"; return 1; fi
    if [[ "$ok" -eq 0 ]]; then echo "the proven-red spec covers no changed source (a throwaway red spec cannot unlock exemptions)"; return 1; fi

    _rpe_ledger "$path" "$category" "$reason"
    echo "$category: $reason (coverage map: no overlap with the changed source; ledgered)"
    return 0
}

# exempt_red_only PATH — --red-only mode only: a characterization spec that passes on its parent (the code it
# pins already exists). Accepted when ALL hold: the red commit body has `Red-proof-exempt: <PATH> — characterization:
# <reason>`; PATH has a coverage-map entry with at least one covered source file; every covered source file exists
# in the parent tree RED_BASE_REV; the commit adds no non-test file. Ledgered on acceptance. Never used in slice mode.
exempt_red_only() {
    local path="$1" cov src st p
    _rpe_trailer "$path"
    if [[ "$_RPE_SAW" -eq 0 ]]; then echo "no Red-proof-exempt trailer for $path in the red commit body"; return 1; fi
    if [[ -z "$_RPE_CAT" ]]; then echo "unknown category (or empty reason) in the Red-proof-exempt trailer; use: characterization"; return 1; fi
    if [[ "$_RPE_CAT" != characterization ]]; then echo "category $_RPE_CAT is not accepted in --red-only mode (only characterization; regression-guard and landed-elsewhere need slice mode)"; return 1; fi
    while IFS=$'\t' read -r st p; do
        if [[ -n "$p" ]] && ! looks_like_test "$p"; then echo "the commit adds non-test file $p: --red-only exemption is for test-only commits"; return 1; fi
    done < <(diff_paths "$RED_BASE_REV" "$RED_FILE_REV" "." "AMD")
    if ! cov="$(_rpe_covered "$path")" || [[ -z "$cov" ]]; then echo "no coverage-map entry (or no covered source file) for $path (unmapped specs are never exempt)"; return 1; fi
    while IFS= read -r src; do
        [[ -n "$src" ]] || continue
        if ! "${JJ[@]}" file show -r "$RED_BASE_REV" -- "$(fileset_quote "$src")" >/dev/null 2>&1; then
            echo "covered source $src does not exist in the parent tree: the spec does not characterize existing code"; return 1
        fi
    done <<<"$cov"
    _rpe_ledger "$path" characterization "$_RPE_REASON"
    echo "characterization: $_RPE_REASON (coverage map: source exists at parent; ledgered)"
    return 0
}

_rpe_ledger() { # _rpe_ledger FILE CATEGORY REASON
    local led log
    log="${RED_PROOF_LOG:-${RED_PROOF_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/rule-toolkit}/red-proof-log.jsonl}"
    led="${RED_PROOF_LEDGER:-$(dirname "$log")/red-proof-ledger.jsonl}"
    mkdir -p "$(dirname "$led")" 2>/dev/null || return 0
    jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg file "$1" --arg category "$2" --arg reason "$3" \
        --arg commit "$RED_FILE_REV" --arg green "$GREEN_FILE_REV" --arg session "${CLAUDE_SESSION_NAME:-}" --arg repo "$ROOT_DIR_RESOLVED" \
        '{ts: $ts, kind: "red-proof-exempt", file: $file, category: $category, reason: $reason, commit: $commit, green: $green, session: $session, repo: $repo}' \
        >> "$led" 2>/dev/null || true
}
