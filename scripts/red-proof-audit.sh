#!/usr/bin/env bash
# red-proof-audit.sh — answer red-proof gate audit questions from the verdict
# log (see check-red-proof.sh) instead of grepping transcripts.
#
#   red-proof-audit.sh [--since YYYY-MM-DD]   verdict totals, could-not-run causes,
#                                             --allow-no-tests use, uncovered test
#                                             paths, new-file-red count, per repo
#   red-proof-audit.sh --unproven             test files added in this workspace's
#                                             unmerged commits with no logged pass
#                                             (warn-only; used by merge-now.sh)
#   red-proof-audit.sh --failed               exit 10 when a commit in the unmerged range has a
#                                             logged verdict=fail and no later pass (BLOCKING;
#                                             merge-now.sh refuses to merge)
#   red-proof-audit.sh --red-head             exit 11 when the newest unmerged commit (@-) changes only
#                                             windmill/ spec files, none landed as describe.skip/it.skip
#                                             (BLOCKING; merge-now.sh refuses: the Windmill deploy runs
#                                             the whole suite, so a spec-only red tip fails every deploy)
#
#   red-proof-audit.sh --red-commits [--commits "<id> ..."]
#                                             exit 12 when a test-only commit in the unmerged range (or
#                                             in --commits) has no red-only pass for its current specs
#                                             (BLOCKING; merge-now.sh and slice-done.sh). A commit that
#                                             changes only test files is a red commit: it needs
#                                             `check-red-proof.sh --red-only <rev>` (pass, spec hash
#                                             matching), or is a skip toggle (only adds/removes
#                                             .skip on existing specs; automatic), or carries a
#                                             `Test-maintenance: <reason>` trailer and adds no spec
#                                             file. The last two are appended to the ledger
#                                             $RED_PROOF_LEDGER (default red-proof-ledger.jsonl beside the log).
#
#   red-proof-audit.sh --exemptions [--since YYYY-MM-DD]
#                                             the ledger review: every exemption (red-proof-exempt),
#                                             test-maintenance and skip-toggle pass in $RED_PROOF_LEDGER
#                                             as one JSON object per line, oldest first, optionally only
#                                             entries with ts >= the date. Silent when there are none.
#                                             The weekly review (systemd/weekly-review-prompt.md) posts
#                                             each new entry as a dev suggestion (tag red-proof-exemption).
#
# The log is $RED_PROOF_LOG (default
# ~/.local/state/rule-toolkit/red-proof-log.jsonl). Records before
# 2026-10-09 are schema 1 (verdict + exitCode only): they count in the totals but
# carry no causes or uncovered paths.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/looks-like-test.sh
source "$SCRIPT_DIR/lib/looks-like-test.sh"
# shellcheck source=lib/jj-main-repo.sh
source "$SCRIPT_DIR/lib/jj-main-repo.sh"
LOG="${RED_PROOF_LOG:-${RED_PROOF_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/rule-toolkit}/red-proof-log.jsonl}"

SINCE="" MODE=report COMMITS_OVERRIDE=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --since) SINCE="$2"; shift 2 ;;
        --unproven) MODE=unproven; shift ;;
        --failed) MODE=failed; shift ;;
        --red-head) MODE=red-head; shift ;;
        --red-commits) MODE=red-commits; shift ;;
        --exemptions) MODE=exemptions; shift ;;
        --commits) COMMITS_OVERRIDE="$2"; shift 2 ;;
        -h|--help) sed -n 2,38p "${BASH_SOURCE[0]}"; exit 0 ;;
        *) echo "red-proof-audit.sh: unknown argument '$1'" >&2; exit 2 ;;
    esac
done

if [[ "$MODE" == exemptions ]]; then
    LEDGER="${RED_PROOF_LEDGER:-$(dirname "$LOG")/red-proof-ledger.jsonl}"
    [[ -s "$LEDGER" ]] || exit 0
    jq -c --arg since "$SINCE" 'select($since == "" or .ts >= $since)' "$LEDGER"
    exit 0
fi

if [[ "$MODE" == unproven ]]; then
    ROOT="$(jj workspace root 2>/dev/null)" || exit 0
    cd "$ROOT" || exit 0
    # Commits only this workspace has (not yet in the shared checkout's history).
    commits="$(jj log --ignore-working-copy --no-graph -r 'default@..@-' -T 'commit_id ++ "\n"' 2>/dev/null)" || exit 0
    [[ -n "$commits" ]] || exit 0
    tests=() first=""
    while IFS= read -r c; do
        [[ -z "$c" ]] && continue
        while IFS= read -r line; do
            st="${line%% *}"; path="${line#* }"
            [[ "$st" == A || "$st" == M ]] || continue
            if looks_like_test "$path"; then tests+=("$path"); first="$c"; fi
        done < <(jj diff --ignore-working-copy --summary -r "$c" 2>/dev/null)
    done <<<"$commits"
    [[ "${#tests[@]}" -gt 0 ]] || exit 0
    # A pass logged against the main repo (e.g. run with --repo <main checkout>) counts too.
    MAIN="$(jj_main_repo_dir "$ROOT")" || MAIN=""
    if [[ -f "$LOG" ]] && jq -se --arg repo "$ROOT" --arg main "$MAIN" 'any(.[]; (.repo == $repo or ($main != "" and .repo == $main)) and .verdict == "pass")' "$LOG" >/dev/null 2>&1; then
        exit 0
    fi
    echo "red-proof: this merge adds/changes ${#tests[@]} test file(s) but no passing red-proof run is logged for this workspace:" >&2
    printf '  %s\n' "${tests[@]}" | sort -u | head -8 >&2
    echo "  prove it: bash scripts/check-red-proof.sh --red <wip-commit> --green @-   (single commit: check-red-proof.sh <rev>)" >&2
    echo "  (warning only; the merge proceeds. If a runner is missing, add it under scripts/red-proof-runners/.)" >&2
    exit 0
fi

if [[ "$MODE" == failed ]]; then
    ROOT="$(jj workspace root 2>/dev/null)" || exit 0
    cd "$ROOT" || exit 0
    commits="$(jj log --ignore-working-copy --no-graph -r 'default@..@-' -T 'commit_id ++ "\n"' 2>/dev/null)" || exit 0
    [[ -n "$commits" && -f "$LOG" ]] || exit 0
    # A commit is blocked when its newest record is a fail. A later pass for the same green
    # commit, or for any other commit of this range (the fix), clears it. Log order is time order.
    bad="$(jq -rs --arg commits "$commits" '
        ($commits | split("\n") | map(select(. != ""))) as $c
        | [.[] | select(.green as $g | $c | index($g))] as $r
        | ($r | map(.verdict == "pass") | rindex(true) // -1) as $lastpass
        | [range(0; $r | length) as $i | select($i > $lastpass) | $r[$i] | select(.verdict == "fail")] | unique_by(.green)
        | .[] | "\(.green[0:12]) (red \(.red[0:12]), \(.ts))"' "$LOG" 2>/dev/null)" || exit 0
    [[ -n "$bad" ]] || exit 0
    echo "red-proof: MERGE BLOCKED. check-red-proof.sh recorded verdict=fail for this workspace's commit(s) and no later pass:" >&2
    printf '  %s\n' "$bad" >&2
    echo "  fix the slice (a green-before test proves nothing; a still-red test must be fixed), amend/new commit, then re-run:" >&2
    echo "    bash scripts/check-red-proof.sh --red <wip-commit> --green @-   (do not pipe it through tail: the verdict line and exit code are the gate)" >&2
    exit 10
fi

if [[ "$MODE" == red-commits ]]; then
    # shellcheck source=lib/red-only-record.sh
    source "$SCRIPT_DIR/lib/red-only-record.sh"
    ROOT="$(jj workspace root 2>/dev/null)" || exit 0
    cd "$ROOT" || exit 0
    if [[ -n "$COMMITS_OVERRIDE" ]]; then
        commits="$(tr ' ' '\n' <<<"$COMMITS_OVERRIDE")"
    else
        commits="$(jj log --ignore-working-copy --no-graph -r 'default@..@-' -T 'commit_id ++ "\n"' 2>/dev/null)" || exit 0
    fi
    [[ -n "$commits" ]] || exit 0
    LEDGER="${RED_PROOF_LEDGER:-$(dirname "$LOG")/red-proof-ledger.jsonl}"
    ledger_add() { # ledger_add KIND COMMIT CHANGE_ID REASON FILES...
        local kind="$1" c="$2" cid="$3" reason="$4"; shift 4
        mkdir -p "$(dirname "$LEDGER")" 2>/dev/null || return 0
        if [[ -f "$LEDGER" ]] && jq -se --arg k "$kind" --arg c "$cid" 'any(.[]; .kind == $k and .changeId == $c)' "$LEDGER" >/dev/null 2>&1; then return 0; fi
        jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg kind "$kind" --arg commit "$c" --arg cid "$cid" \
            --arg reason "$reason" --arg session "${CLAUDE_SESSION_NAME:-}" --arg repo "$ROOT" \
            '{ts: $ts, kind: $kind, commit: $commit, changeId: $cid, reason: $reason, session: $session, repo: $repo, files: $ARGS.positional}' \
            --args "$@" >> "$LEDGER" 2>/dev/null || true
    }
    # Same skip-stripping on both sides: equal text means the commit only toggled skips.
    strip_skip() { sed -E 's/\b(describe|it|test)\.skip\(/\1(/g'; }
    blocked=()
    while IFS= read -r c; do
        [[ -n "$c" ]] || continue
        other=0; specs=(); added=0
        while IFS= read -r line; do
            st="${line%% *}"; path="${line#* }"
            if looks_like_test "$path"; then
                [[ "$st" == D ]] && continue
                specs+=("$path"); [[ "$st" == A ]] && added=1
            else
                other=1
            fi
        done < <(jj diff --ignore-working-copy --summary -r "$c" 2>/dev/null)
        [[ "$other" -eq 0 && "${#specs[@]}" -gt 0 ]] || continue   # not a test-only (red) commit
        cid="$(red_only_change_id "$c")"; sha="$(red_only_specs_sha "$c")"
        rec="$(red_only_dir)/$cid.json"
        if [[ -f "$rec" ]] && jq -e --arg s "$sha" '(.verdict == "red-only-pass" or .verdict == "no-tests" or .verdict == "no-tests-allowed") and .specsSha == $s' "$rec" >/dev/null 2>&1; then continue; fi
        # Skip toggle: with skips stripped every spec is unchanged (and existed before).
        toggle=0
        if [[ "$added" -eq 0 ]]; then
            toggle=1
            for path in "${specs[@]}"; do
                new="$(jj file show --ignore-working-copy -r "$c" -- "root-file:\"$path\"" 2>/dev/null | strip_skip)"
                old="$(jj file show --ignore-working-copy -r "${c}-" -- "root-file:\"$path\"" 2>/dev/null | strip_skip)"
                [[ "$new" == "$old" ]] || { toggle=0; break; }
            done
        fi
        if [[ "$toggle" -eq 1 ]]; then ledger_add skip-toggle "$c" "$cid" "only adds/removes .skip on existing specs" "${specs[@]}"; continue; fi
        reason="$(jj log --ignore-working-copy --no-graph -r "$c" -T description 2>/dev/null | sed -nE 's/^Test-maintenance:[[:space:]]*(.*[^[:space:]])[[:space:]]*$/\1/p' | head -n1)"
        if [[ -n "$reason" && "$added" -eq 0 ]]; then ledger_add test-maintenance "$c" "$cid" "$reason" "${specs[@]}"; continue; fi
        why="no red-only pass for these specs"
        [[ -n "$reason" && "$added" -eq 1 ]] && why="Test-maintenance refused: the commit adds a new spec file"
        blocked+=("${c:0:12} ($why): ${specs[*]}")
    done <<<"$commits"
    [[ "${#blocked[@]}" -eq 0 ]] && exit 0
    echo "red-proof: MERGE BLOCKED. A commit that changes only test files is a red commit and must be proven red by itself:" >&2
    printf '  %s\n' "${blocked[@]}" | head -8 >&2
    echo "  prove it:  bash scripts/check-red-proof.sh --red-only <commit>   (each spec must FAIL against its parent; an already-green spec is refused)" >&2
    echo "  a green-before maintenance edit (no new spec file) instead needs a 'Test-maintenance: <reason>' line in the commit body; a characterization spec (passes on its parent, covers existing code) can instead carry 'Red-proof-exempt: <file> — characterization: <reason>'; all are reviewed weekly." >&2
    exit 12
fi

if [[ "$MODE" == red-head ]]; then
    ROOT="$(jj workspace root 2>/dev/null)" || exit 0
    cd "$ROOT" || exit 0
    # Only the tip matters: an earlier red commit with a green commit above it is fine.
    jj log --ignore-working-copy --no-graph -r 'default@..@- & @-' -T 'commit_id' 2>/dev/null | grep -q . || exit 0
    specs=()
    while IFS= read -r line; do
        st="${line%% *}"; path="${line#* }"
        [[ "$st" == D ]] && continue
        if [[ "$path" == windmill/* ]] && looks_like_test "$path"; then
            # A temporary describe.skip/it.skip is the sanctioned way to land a red windmill spec.
            jj file show --ignore-working-copy -r @- "$path" 2>/dev/null | grep -Eq '(describe|it|test)\.skip\(' && continue
            specs+=("$path")
        else
            exit 0   # the tip carries non-spec work (or a non-windmill file): green rides along
        fi
    done < <(jj diff --ignore-working-copy --summary -r @- 2>/dev/null)
    [[ "${#specs[@]}" -gt 0 ]] || exit 0
    echo "red-proof: MERGE BLOCKED. The newest commit changes only windmill spec file(s) and none is skipped:" >&2
    printf '  %s\n' "${specs[@]}" | head -8 >&2
    echo "  The Windmill deploy runs the whole vitest suite, so this red spec would fail every unrelated deploy until its green commit lands." >&2
    echo "  Fix: land the green commit on top first, or add a temporary describe.skip in its own commit (the green step removes it)." >&2
    exit 11
fi

[[ -f "$LOG" ]] || { echo "no log at $LOG" >&2; exit 1; }
jq -s --arg since "$SINCE" '
  map(select($since == "" or .ts >= $since)) as $r
  def repo_name: (.repo | split("/") | last)
  { runs: ($r|length),
    since: ($r|map(.ts)|min),
    verdicts: ($r|group_by(.verdict)|map({(.[0].verdict): length})|add),
    exit2_share: (if ($r|length)==0 then 0 else ((($r|map(select(.exitCode==2))|length) * 100 / ($r|length))|floor) end),
    allow_no_tests_used: ($r|map(select(.allowNoTests==true))|length),
    schema2_runs: ($r|map(select(.schema==2))|length),
    by_repo: ($r|group_by(repo_name)|map({(.[0]|repo_name): (map(.verdict)|group_by(.)|map({(.[0]): length})|add)})|add),
    could_not_run_causes: ($r|map(.causes // [])|flatten|group_by(.kind)|map({(.[0].kind): length})|add),
    new_file_red: ($r|map(.files // [])|flatten|map(select((.red.note // "")|startswith("new-file-red")))|length),
    top_uncovered: ($r|map(.uncovered // [])|flatten|group_by(.)|map({path: .[0], n: length})|sort_by(-.n)|.[0:10])
  }' "$LOG"
