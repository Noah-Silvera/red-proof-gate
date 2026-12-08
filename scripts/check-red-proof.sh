#!/usr/bin/env bash
# check-red-proof.sh — verify a TDD red/green proof: a changed test file must
# FAIL against the "before" state and PASS against the "after" state. This
# makes the prose TDD convention in the global CLAUDE.md ("each slice's
# failing high-level spec lands first as its own WIP/red commit") checkable
# instead of trust-based. "A test that passes both before and after proves
# nothing" — that is exactly the case this script is built to catch.
#
# Modes:
#   check-red-proof.sh --red <revR> --green <revG>   (slice mode)
#     T = test files added/changed in revR (the WIP/red commit).
#     Red proof:   run T against revR's own tree — at least one must FAIL.
#     Green proof: run T against revG's own tree — all must PASS.
#
#   check-red-proof.sh <rev>                          (single-commit mode)
#     T = test files added/changed in rev. P = rev's parent.
#     Red proof:   run rev's version of T against P's tree with T overlaid
#                  on top — at least one must FAIL.
#     Green proof: run rev's version of T against rev's own tree — all pass.
#
#   check-red-proof.sh --red-only <rev>               (red-commit mode)
#     For a commit whose diff touches only test files. T = spec files added/changed in rev; each
#     must FAIL against rev's parent with T overlaid (a module-resolution crash counts as red). No green
#     side. Verdict red-only-pass / red-only-fail; the result is recorded in
#     <record dir>/red-only/<change id>.json with a hash of the specs, which red-proof-audit.sh
#     --red-commits (merge-now.sh, slice-done.sh) requires for every test-only commit.
#     A spec that already passes on the parent is refused unless the commit body carries a
#     `Red-proof-exempt: <spec> — characterization: <reason>` trailer (see "Red-only characterization").
#
# Widening (coverage-mapped targeted test runs, step 17): after T is known, the script asks
# `test-changed.sh --rev <green> --dry-run -- T` which UNREQUESTED tests reach the changed code.
# Those are green-side regression checks only: each must PASS on the green tree (REGRESSION-OK /
# REGRESSION), is never held to the red requirement, and is limited to packages T already
# exports. A selector error, a passthrough module or an empty answer adds nothing, so the gate
# is never weaker than T alone. RED_PROOF_TARGETED=0 skips it; RED_PROOF_TEST_CHANGED overrides
# the selector path.
#
# Every jj invocation is read-only (--ignore-working-copy, never `jj new`/
# `describe`/etc). Trees are materialized into mktemp dirs via `jj file
# list` + `jj file show`; nothing is checked out via a JJ workspace.
#
# Exit codes:
#   0 — proof holds (or --report-only, or --allow-no-tests with no tests)
#   1 — proof fails: a test was green on the "before" tree (proves nothing)
#       or still red on the "after" tree
#   2 — could-not-run: no runner matched, tree export failed, the runner
#       crashed without producing test output, or no test files changed
#       (NO-TESTS, unless --allow-no-tests)
#
# Flags:
#   --repo <dir>          jj repo to operate on (default: .)
#   --runners <file>      runner rules JSON (default: scripts/red-proof-runners.json, or
#                         scripts/red-proof-runners/<repo basename>.json if present)
#   --allow-no-tests      NO-TESTS becomes an exit-0 note instead of exit 2
#   --report-only         always exit 0; verdict is printed, not enforced
#   --json                emit a JSON verdict object on stdout
#
# Every run that gets past argument parsing appends one JSONL line to
# $RED_PROOF_LOG (default
# ~/.local/state/rule-toolkit/red-proof-log.jsonl, outside the repo;
# $RED_PROOF_STATE_DIR overrides the directory) so coverage gaps and the
# false-verdict rate can be counted without grepping transcripts. Fields:
#   schema 2, ts, repo (resolved repo root), mode, red/green (resolved commit
#   ids; single mode logs the rev as red=parent green=rev), verdict, exitCode,
#   reportOnly, allowNoTests, runners (runner file basename),
#   uncovered  (changed paths no runner matched),
#   causes     ({kind, detail} for every could-not-run reason: export-failed,
#               extra-root-failed, deps-missing, file-missing, runner-crash-red,
#               runner-crash-green, setup-error),
#   files      (per test file: path, red/green status + note, crash tails).
# A run that dies before reaching a verdict (bad rev, not a jj repo, missing
# runners file, unexpected error under set -e) is still logged, with verdict
# "aborted" / "could-not-run" and a setup-error cause. Logging is best-effort
# and never changes the exit code. The latest verdict per green commit is also written to
# $RED_PROOF_RECORD_DIR/<green commit>.json (default: red-proof/ beside the verdict log; slice-done.sh reads it).
# RED_PROOF_PHASE_TIMEOUT (default 600 s) kills any single runner invocation that hangs (process
# group, then SIGKILL after 10 s) and reports it as a runner crash with a "TIMEOUT:" note.
# Per-file exemption (slice mode): a green-before spec passes only through lib/red-proof-exempt.sh: the red
# commit body has `Red-proof-exempt: <file> — <category>: <reason>` (characterization | regression-guard |
# landed-elsewhere), the file has a coverage-map entry ($RED_PROOF_COVERAGE_MAP_DIR, default
# e2e/results/coverage-test-map) with no overlap with the source the slice changed, and another spec is proven
# red AND covers changed source. Each pass is appended to $RED_PROOF_LEDGER (red-proof-ledger.jsonl).
# Red-only characterization path (--red-only only): a spec that passes on its parent is accepted when the red commit body
# has `Red-proof-exempt: <file> — characterization: <reason>`, the coverage map shows the spec covers source files that
# all exist in the parent tree, and the commit adds no non-test file (exempt_red_only). It is ledgered like the slice-mode
# exemptions and does not count as proven red; slice mode keeps its own rules above.
# Related trailers (checked outside this script): `No-red: <reason>` (slice-done.sh, docs/config-only step) and
# `Test-maintenance: <reason>` (red-proof-audit.sh --red-commits, green-before test-only edit, no new spec file).
# Every use of all three trailers is reviewed weekly: red-proof-audit.sh --exemptions.
# Red-side classification: a runner crash on the red tree is accepted as a
# legitimate red ("new-file-red" in the file's redNote) when the test fails only
# because the slice has not yet added the file it needs: either the crash text
# names a file added later, or it is a module-resolution crash, the green tree
# passes, and the slice adds non-test files. Anything else stays could-not-run.
set -euo pipefail

# Hard cap per runner invocation (seconds). A timeout is reported as a runner crash
# (could-not-run, "TIMEOUT:" in the crash tail), never as red or green.
RED_PROOF_PHASE_TIMEOUT="${RED_PROOF_PHASE_TIMEOUT:-600}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/looks-like-test.sh
source "$SCRIPT_DIR/lib/looks-like-test.sh"
# shellcheck source=lib/jj-main-repo.sh
source "$SCRIPT_DIR/lib/jj-main-repo.sh"

REPO="."
RUNNERS_FILE="$SCRIPT_DIR/red-proof-runners.json"
RUNNERS_EXPLICIT=0
ALLOW_NO_TESTS=0
REPORT_ONLY=0
JSON_OUT=0
MODE=""
RED_ONLY=0
SIDES=(red green)   # --red-only runs the red side alone
REV_R="" REV_G="" REV_SINGLE=""
LOG_ENABLED=0
VERDICT="unknown"
JSON_FILES=()
START_EPOCH="$(date +%s)"
RED_LOG_REV="" GREEN_LOG_REV=""
CAUSES=()      # JSON objects {kind, detail}: why a run was could-not-run
UNCOVERED=()   # changed paths no runner matched

usage() {
    cat >&2 <<'USAGE'
Usage:
  check-red-proof.sh --red <revR> --green <revG> [options]
  check-red-proof.sh <rev> [options]
  check-red-proof.sh --red-only <rev> [options]

Options:
  --repo <dir>       jj repo to operate on (default: .)
  --runners <file>   runner rules JSON (default: scripts/red-proof-runners.json, or
                     scripts/red-proof-runners/<repo basename>.json if present)
  --allow-no-tests   NO-TESTS becomes exit 0 instead of exit 2
  --report-only      always exit 0, verdict is printed only
  --json             emit a JSON verdict object
USAGE
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --red) REV_R="$2"; shift 2 ;;
        --green) REV_G="$2"; shift 2 ;;
        --repo) REPO="$2"; shift 2 ;;
        --runners) RUNNERS_FILE="$2"; RUNNERS_EXPLICIT=1; shift 2 ;;
        --red-only) REV_SINGLE="$2"; RED_ONLY=1; shift 2 ;;
        --allow-no-tests) ALLOW_NO_TESTS=1; shift ;;
        --report-only) REPORT_ONLY=1; shift ;;
        --json) JSON_OUT=1; shift ;;
        -h|--help) usage; exit 0 ;;
        --*) echo "check-red-proof.sh: unknown flag '$1'" >&2; usage; exit 2 ;;
        *)
            if [[ -n "$REV_SINGLE" ]]; then
                echo "check-red-proof.sh: unexpected extra argument '$1'" >&2
                usage; exit 2
            fi
            REV_SINGLE="$1"; shift ;;
    esac
done

if [[ -n "$REV_R" || -n "$REV_G" ]]; then
    if [[ -z "$REV_R" || -z "$REV_G" ]]; then
        echo "check-red-proof.sh: --red and --green must both be given" >&2
        exit 2
    fi
    if [[ -n "$REV_SINGLE" ]]; then
        echo "check-red-proof.sh: cannot combine --red/--green with a single rev" >&2
        exit 2
    fi
    MODE="slice"
elif [[ -n "$REV_SINGLE" ]]; then
    MODE="single"
    if [[ "$RED_ONLY" -eq 1 ]]; then MODE="red-only"; SIDES=(red); fi
else
    usage
    exit 2
fi

# From here on every exit — including early aborts — appends a log record.
LOG_ENABLED=1
TMPDIR_RP=""
ROOT_DIR_RESOLVED=""

# add_cause KIND DETAIL — records why a run could not be certified.
add_cause() {
    CAUSES+=("$(jq -cn --arg kind "$1" --arg detail "${2:-}" '{kind: $kind, detail: $detail}')")
}

# log_verdict RC — appends the JSONL record. Best-effort: never fails the run.
log_verdict() {
    local rc="$1" log_file rec_dir repo_logged verdict_logged causes_json files_json uncovered_json
    [[ "$LOG_ENABLED" -eq 1 ]] || return 0
    command -v jq >/dev/null 2>&1 || return 0
    # Runner failures that never reached a verdict (set -e abort, bad rev…).
    verdict_logged="$VERDICT"
    if [[ "$verdict_logged" == "unknown" ]]; then
        verdict_logged="aborted"
        [[ "${#CAUSES[@]}" -eq 0 ]] && add_cause "setup-error" "exited $rc before a verdict"
    fi
    repo_logged="${ROOT_DIR_RESOLVED:-$REPO}"
    log_file="${RED_PROOF_LOG:-${RED_PROOF_STATE_DIR:-${RULE_TOOLKIT_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/rule-toolkit}}/red-proof-log.jsonl}"
    mkdir -p "$(dirname "$log_file")" 2>/dev/null || true
    causes_json="[]"; files_json="[]"; uncovered_json="[]"
    [[ "${#CAUSES[@]}" -gt 0 ]] && causes_json="[$(IFS=,; echo "${CAUSES[*]}")]"
    [[ "${#JSON_FILES[@]}" -gt 0 ]] && files_json="[$(IFS=,; echo "${JSON_FILES[*]}")]"
    [[ "${#UNCOVERED[@]}" -gt 0 ]] && uncovered_json="$(jq -cn '$ARGS.positional' --args "${UNCOVERED[@]}")"
    jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg repo "$repo_logged" \
        --arg mode "$MODE" --arg verdict "$verdict_logged" --argjson exitCode "$rc" \
        --arg reportOnly "$REPORT_ONLY" --arg allow "$ALLOW_NO_TESTS" \
        --arg red "$RED_LOG_REV" --arg green "$GREEN_LOG_REV" \
        --arg runners "$(basename "$RUNNERS_FILE")" \
        --argjson dur "$(( $(date +%s) - START_EPOCH ))" \
        --argjson causes "$causes_json" --argjson files "$files_json" --argjson uncovered "$uncovered_json" \
        '{schema: 2, ts: $ts, repo: $repo, mode: $mode, red: $red, green: $green, verdict: $verdict,
          exitCode: $exitCode, reportOnly: ($reportOnly == "1"), allowNoTests: ($allow == "1"),
          runners: $runners, durationSec: $dur, uncovered: $uncovered, causes: $causes, files: $files}' \
        >> "$log_file" 2>/dev/null || true
    # Per-change record: slice-done.sh reads "the last red-proof run for this step". Kept beside the
    # verdict log, not in the repo: this script must never touch the working copy it checks.
    if [[ -n "$GREEN_LOG_REV" ]]; then
        rec_dir="${RED_PROOF_RECORD_DIR:-$(dirname "$log_file")/red-proof}"
        mkdir -p "$rec_dir" 2>/dev/null && \
        jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg mode "$MODE" --arg verdict "$verdict_logged" \
            --arg red "$RED_LOG_REV" --arg green "$GREEN_LOG_REV" --argjson exitCode "$rc" \
            '{ts: $ts, mode: $mode, red: $red, green: $green, verdict: $verdict, exitCode: $exitCode}' \
            > "$rec_dir/$GREEN_LOG_REV.json" 2>/dev/null || true
    fi
}

on_exit() {
    local rc=$?
    set +e
    # report-only exits 0 but the log keeps the verdict's own exit code.
    log_verdict "$rc"
    [[ -n "$TMPDIR_RP" ]] && rm -rf "$TMPDIR_RP"
}
trap on_exit EXIT

if [[ ! -f "$RUNNERS_FILE" ]]; then
    echo "check-red-proof.sh: runners file not found: $RUNNERS_FILE" >&2
    add_cause "setup-error" "runners file not found: $RUNNERS_FILE"
    exit 2
fi

if ! ROOT_DIR_RESOLVED="$(jj --ignore-working-copy -R "$REPO" root 2>&1)"; then
    echo "check-red-proof.sh: '$REPO' is not a JJ repository (or jj failed): $ROOT_DIR_RESOLVED" >&2
    add_cause "setup-error" "not a jj repository: $REPO"
    ROOT_DIR_RESOLVED=""
    exit 2
fi
cd "$ROOT_DIR_RESOLVED"

# Per-repo runners (nested repos): scripts/red-proof-runners/<repo name>.json.
# The repo name is the directory basename, or, in a launcher workspace
# (<repo>-<session-slug>-claude), the longest per-repo config name that prefixes
# the basename. A nested repo (not the servers repo that holds this script) with
# no matching config is a hard error: silently falling back to the root runners
# made the gate report NO-TESTS for repos it never covered.
if [[ "$RUNNERS_EXPLICIT" -eq 0 ]]; then
    # shellcheck source=lib/red-proof-runner-resolve.sh
    source "$SCRIPT_DIR/lib/red-proof-runner-resolve.sh"
    resolve_red_proof_runners "$ROOT_DIR_RESOLVED"
fi

JJ=(jj --ignore-working-copy)

TMPDIR_RP="$(mktemp -d)"

# ---------------------------------------------------------------------------
# jj plumbing helpers
# ---------------------------------------------------------------------------

# fileset_quote PATH — wraps PATH as a jj root-file: fileset literal
# (exact file/path match, no directory-prefix expansion).
fileset_quote() {
    local path="$1"
    path="${path//\\/\\\\}"
    path="${path//\"/\\\"}"
    printf 'root-file:"%s"' "$path"
}

# fileset_quote_prefix PATH — wraps PATH as a jj root: fileset literal
# (workspace-relative path prefix — matches the dir and everything under it).
fileset_quote_prefix() {
    local path="$1"
    path="${path//\\/\\\\}"
    path="${path//\"/\\\"}"
    printf 'root:"%s"' "$path"
}

# resolve_rev REV — echoes the commit id, or empty + nonzero on failure.
resolve_rev() {
    "${JJ[@]}" log --no-graph -r "$1" -T 'commit_id' 2>/dev/null
}

# diff_paths FROM TO PKGROOT STATUSES — echoes "STATUS<TAB>path" lines for
# changes between FROM and TO scoped to PKGROOT, filtered to STATUSES (a
# string like "AM" — any of A/M/D whose letter appears in it).
diff_paths() {
    local from="$1" to="$2" pkgroot="$3" statuses="$4" fs cmd_extra=()
    if [[ -n "$pkgroot" && "$pkgroot" != "." ]]; then
        fs="$(fileset_quote_prefix "$pkgroot")"
        cmd_extra=(-- "$fs")
    fi
    # `|| true` on the trailing `done`: the while-read loop's own exit
    # status is that of the final (EOF-failing) `read`, which is nonzero —
    # under `set -e`, an `added_files_raw="$(diff_paths ...)"`-style
    # assignment would otherwise abort the whole script on a completely
    # ordinary "0 added files" result. Same class of bug fixed in run_cmd
    # above.
    "${JJ[@]}" diff --summary --from "$from" --to "$to" "${cmd_extra[@]}" 2>/dev/null | while IFS= read -r line; do
        [[ -z "$line" ]] && continue
        local status="${line%% *}" path="${line#* }"
        [[ "$statuses" == *"$status"* ]] && printf '%s\t%s\n' "$status" "$path"
    done || true
}

# pkg_relpath PATH PKGROOT — PATH relative to PKGROOT. A pkgRoot of "." is the
# whole repo, so the path is already relative (it used to be flattened to its
# basename, silently dropping nested files from the export).
pkg_relpath() {
    local path="$1" pkgroot="$2" rel
    if [[ "$pkgroot" == "." ]]; then printf '%s' "$path"; return; fi
    rel="${path#"$pkgroot"/}"
    [[ "$rel" == "$path" ]] && rel="$(basename "$path")"
    printf '%s' "$rel"
}

# materialize_pkg REV PKGROOT DEST — checks out every tracked file under
# PKGROOT at REV into DEST, mirroring paths relative to PKGROOT. Special
# non-file tree entries (symlinks-to-dirs etc, which `jj file show` warns
# about and returns empty for) are skipped rather than written as empty
# files. Returns nonzero if the export itself fails outright.
materialize_pkg() {
    local rev="$1" pkgroot="$2" dest="$3" fs listing path relpath content err skip skipped
    fs="$(fileset_quote_prefix "$pkgroot")"
    # Each line is "path<TAB>executable" so the exec bit survives the export: test
    # scripts that run shims from a tree (scripts/test-lock/bin) need it.
    if ! listing="$("${JJ[@]}" file list -r "$rev" -T 'path ++ "\t" ++ executable ++ "\n"' -- "$fs" 2>&1)"; then
        echo "check-red-proof.sh: jj file list failed for $pkgroot @ $rev: $listing" >&2
        return 1
    fi
    # A single-file root (.jjignore): DEST names the file itself, so write beside it.
    [[ "${listing%%$'\t'*}" == "$pkgroot" ]] && dest="$(dirname "$dest")"
    mkdir -p "$dest"
    while IFS=$'\t' read -r path exe; do
        [[ -z "$path" ]] && continue
        skipped=0
        while IFS= read -r skip; do
            [[ -n "$skip" && "$path" == "$skip"* ]] && { skipped=1; break; }
        done <<<"${EXPORT_SKIP:-}"
        [[ "$skipped" -eq 1 ]] && continue
        relpath="$(pkg_relpath "$path" "$pkgroot")"
        mkdir -p "$dest/$(dirname "$relpath")"
        if ! content="$("${JJ[@]}" file show -r "$rev" -- "$(fileset_quote "$path")" 2>"$TMPDIR_RP/.showerr")"; then
            continue
        fi
        err="$(cat "$TMPDIR_RP/.showerr" 2>/dev/null || true)"
        if [[ "$err" == *"is not a file"* ]]; then
            continue
        fi
        printf '%s' "$content" > "$dest/$relpath"
        if [[ "$exe" == true ]]; then chmod +x "$dest/$relpath"; fi
    done <<<"$listing"
    return 0
}

# overlay_file REV PATH PKGROOT DEST — writes REV's version of PATH (a
# path under PKGROOT) into DEST, mirroring materialize_pkg's layout.
overlay_file() {
    local rev="$1" path="$2" pkgroot="$3" dest="$4" relpath content
    relpath="$(pkg_relpath "$path" "$pkgroot")"
    mkdir -p "$dest/$(dirname "$relpath")"
    if content="$("${JJ[@]}" file show -r "$rev" -- "$(fileset_quote "$path")" 2>/dev/null)"; then
        printf '%s' "$content" > "$dest/$relpath"
        return 0
    fi
    # Absent at REV (the file was deleted there) — remove any stale copy.
    rm -f "$dest/$relpath"
    return 1
}

# ---------------------------------------------------------------------------
# node_modules overlay — never symlink the whole dir (breaks relative
# @scope/* symlinks); build a real dir of per-package, absolute-resolved
# symlinks instead.
# ---------------------------------------------------------------------------
build_node_modules() {
    local live_pkg_dir="$1" dest_pkg_dir="$2" scoped="${3:-}" entry base sub subbase target sdir
    [[ -d "$live_pkg_dir/node_modules" ]] || return 0
    [[ -L "$dest_pkg_dir/node_modules" ]] && rm -f "$dest_pkg_dir/node_modules"  # never write through a link into the live tree
    mkdir -p "$dest_pkg_dir/node_modules"
    # dotglob: without it the `*` below silently skips `.bin`, so any runner
    # invoked through `npx`/a bin shim finds no local executable, tries to
    # fetch it from the network, and the whole check reports could-not-run
    # instead of a real verdict (hit 2026-09-29 on windmill/scripts + vitest).
    # `.` and `..` are never matched by dotglob in bash, so this is safe.
    # `shopt -p dotglob` exits non-zero when the option is currently unset,
    # which would trip `set -e` — hence the `|| true`.
    local _rp_dotglob; _rp_dotglob="$(shopt -p dotglob || true)"
    shopt -s dotglob
    for entry in "$live_pkg_dir/node_modules"/*; do
        [[ -e "$entry" ]] || continue
        base="$(basename "$entry")"
        if [[ "$base" == @* && -d "$entry" ]]; then
            mkdir -p "$dest_pkg_dir/node_modules/$base"
            for sub in "$entry"/*; do
                [[ -e "$sub" || -L "$sub" ]] || continue
                subbase="$(basename "$sub")"
                target="$(readlink -f "$sub" || true)"
                # Dangling container-relative @scope link: re-point at <repo>/<dir>/<pkg>.
                if [[ ( -z "$target" || ! -e "$target" ) && -n "$scoped" ]]; then
                    sdir="$(awk -F'\t' -v k="$base" '$1==k{print $2}' <<<"$scoped")"
                    [[ -n "$sdir" && -e "$ROOT_DIR_RESOLVED/$sdir/$subbase" ]] && target="$(readlink -f "$ROOT_DIR_RESOLVED/$sdir/$subbase")"
                fi
                [[ -n "$target" ]] || continue
                ln -sfn "$target" "$dest_pkg_dir/node_modules/$base/$subbase"
            done
        else
            target="$(readlink -f "$entry")"
            ln -sfn "$target" "$dest_pkg_dir/node_modules/$base"
        fi
    done
    eval "$_rp_dotglob"
}

# ---------------------------------------------------------------------------
# Runner matching (data-driven, scripts/red-proof-runners.json). NOTE: this
# script uses bash's `[[ str == pattern ]]` glob matching, where a bare `*`
# already spans `/` — so "windmill/scripts/*.test.ts" matches both
# "windmill/scripts/x.test.ts" and "windmill/scripts/f/a/b.test.ts" with no
# need for a literal "**" segment.
# ---------------------------------------------------------------------------
RUNNER_COUNT="$(jq 'length' "$RUNNERS_FILE")"

# find_runner PATH — echoes "pkgRoot<TAB>cmd" for the first matching runner,
# or nothing if none match. Optional "extraRoots" are fetched separately via
# runner_extra_roots so the TAB-delimited shape stays unchanged.
find_runner() {
    local path="$1" i match pkgroot cmd
    for ((i = 0; i < RUNNER_COUNT; i++)); do
        match="$(jq -r ".[$i].match" "$RUNNERS_FILE")"
        if [[ "$path" == $match ]]; then
            pkgroot="$(jq -r ".[$i].pkgRoot" "$RUNNERS_FILE")"
            cmd="$(jq -r ".[$i].cmd" "$RUNNERS_FILE")"
            printf '%s\t%s\n' "$pkgroot" "$cmd"
            return 0
        fi
    done
    return 1
}

# runner_extra_roots PATH — echoes the extraRoots (one per line) of the first
# matching runner; nothing if absent/null/empty.
runner_extra_roots() {
    local path="$1" i match
    for ((i = 0; i < RUNNER_COUNT; i++)); do
        match="$(jq -r ".[$i].match" "$RUNNERS_FILE")"
        if [[ "$path" == $match ]]; then
            jq -r ".[$i].extraRoots // [] | .[]" "$RUNNERS_FILE"
            return 0
        fi
    done
    return 0
}

# runner_link PATH — newline-separated "link" entries (repo-relative paths) of
# the first matching runner; runner_scoped PATH — "scopedLinks" as "scope<TAB>dir" lines.
runner_link() {
    local path="$1" i match
    for ((i = 0; i < RUNNER_COUNT; i++)); do
        match="$(jq -r ".[$i].match" "$RUNNERS_FILE")"
        if [[ "$path" == $match ]]; then jq -r ".[$i].link // [] | .[]" "$RUNNERS_FILE"; return 0; fi
    done
    return 0
}
runner_scoped() {
    local path="$1" i match
    for ((i = 0; i < RUNNER_COUNT; i++)); do
        match="$(jq -r ".[$i].match" "$RUNNERS_FILE")"
        if [[ "$path" == $match ]]; then
            jq -r ".[$i].scopedLinks // {} | to_entries[] | [.key, .value] | @tsv" "$RUNNERS_FILE"; return 0
        fi
    done
    return 0
}

# runner_skip PATH — "skipPrefixes" (repo-relative path prefixes, one per line)
# of the first matching runner: tracked paths left out of the export (vendored
# trees such as a committed node_modules, where one `jj file show` per file
# would dominate the run).
runner_skip() {
    local path="$1" i match
    for ((i = 0; i < RUNNER_COUNT; i++)); do
        match="$(jq -r ".[$i].match" "$RUNNERS_FILE")"
        if [[ "$path" == $match ]]; then jq -r ".[$i].skipPrefixes // [] | .[]" "$RUNNERS_FILE"; return 0; fi
    done
    return 0
}

# link_deps LIVE_ROOT EXPORT_ROOT PKGROOT LINKS — symlinks each repo-relative
# LINKS path from the live checkout into EXPORT_ROOT when absent there (never
# copies, never writes to the live tree). A missing source under PKGROOT is a
# hard could-not-run: echoes the path and returns 1.
link_deps() {
    local live="$1" export_root="$2" pkgroot="$3" links="$4" rel src dst
    while IFS= read -r rel; do
        [[ -z "$rel" ]] && continue
        # Entries inside a different pkgRoot belong to that group's own node_modules build.
        if [[ "$rel" == */* && "$pkgroot" != "." && "$rel" != "$pkgroot"/* ]]; then continue; fi
        src="$live/$rel"; dst="$export_root/$rel"
        if [[ ! -e "$src" ]]; then
            if [[ "$pkgroot" == "." || "$rel" == "$pkgroot" || "$rel" == "$pkgroot"/* ]]; then
                echo "$src"; return 1
            fi
            continue
        fi
        [[ -e "$dst" || -L "$dst" ]] && continue
        mkdir -p "$(dirname "$dst")"
        ln -s "$(readlink -f "$src")" "$dst"
    done <<<"$links"
    return 0
}

# run_cmd TEMPLATE PKG_DIR FILE_RELPATH — runs TEMPLATE (with {file}
# substituted) in PKG_DIR, setting globals RUN_CMD_RC and RUN_CMD_OUT.
# (Deliberately not returned via a single captured/`read`-split string:
# `read` treats a here-string as a single line, so a multi-line crash
# stack trace piped through it would silently truncate to its first line
# — confirmed while testing the ERR_MODULE_NOT_FOUND crash-classification
# path, which needs the full trace text to match against.)
run_cmd() {
    local template="$1" pkg_dir="$2" file_relpath="$3" cmd
    cmd="${template//\{file\}/$file_relpath}"
    # set +e around the substitution: under `set -e`, a plain assignment
    # from a failing command substitution aborts the whole script before
    # RUN_CMD_RC=$? below ever runs — confirmed while testing the
    # ERR_MODULE_NOT_FOUND crash path (nonzero node exit silently killed
    # the run instead of being classified).
    set +e
    # Runner templates name /usr/bin/node by absolute path, which skips the test-lock PATH
    # shims; test-lock/run gives the run a lock-holding ancestor (re-entrant when this script
    # already runs under the lock).
    # The timeout wraps only the command inside the lock (queueing for the lock does not count),
    # in its own process group, so a hung runner (an unclosed http server keeps `node --test`
    # alive) is killed instead of holding the host test lock for an hour.
    # The spec runs without the launcher session's CLAUDE_* variables (scrubbed inside the lock, so
    # test-lock/run still sees them): a spec asserting a clean launch otherwise fails as a false
    # REGRESSION whenever the gate runs inside a launcher session.
    local -a unset_claude=()
    local _v
    while IFS= read -r _v; do [[ -n "$_v" ]] && unset_claude+=(-u "$_v"); done < <(compgen -e | grep '^CLAUDE_' || true)
    local -a lock_wrap=()
    [[ -f "$SCRIPT_DIR/test-lock/run" ]] && lock_wrap=(bash "$SCRIPT_DIR/test-lock/run")
    RUN_CMD_OUT="$(cd "$pkg_dir" && PATH="/usr/bin:$PATH" "${lock_wrap[@]+"${lock_wrap[@]}"}" \
        timeout -k 10 "$RED_PROOF_PHASE_TIMEOUT" env "${unset_claude[@]+"${unset_claude[@]}"}" bash -c "$cmd" 2>&1)"
    RUN_CMD_RC=$?
    if [[ "$RUN_CMD_RC" -eq 124 || "$RUN_CMD_RC" -eq 137 ]]; then
        RUN_CMD_OUT+=$'\n'"TIMEOUT: runner exceeded ${RED_PROOF_PHASE_TIMEOUT}s and was killed (a test likely left a server/handle open: unref() it or close it in finally/after)"
    fi
    set -e
}

# classify_result EXITCODE OUTPUT — echoes PASS, FAIL, or CRASH.
#
# Heuristic (kept deliberately simple, per spec): exit 0 is always PASS.
# `node --test`'s own summary line ("ℹ fail N") is authoritative when
# present — it distinguishes a real assertion failure from a crash even
# though both produce a nonzero exit. Absent that, a nonzero exit whose
# output contains a module-resolution/interpreter-crash signature (missing
# module, syntax error, command not found) is CRASH — the runner never got
# far enough to produce a real test verdict. Anything else nonzero with a
# recognizable failure marker (assertion text, a "not ok"/"FAILED" style
# summary) is FAIL. Anything nonzero with neither signature is treated as
# CRASH (could-not-run), per spec: "a runner crashed without test output"
# must not be silently treated as a red/green result.
classify_result() {
    local exit_code="$1" output="$2"
    if [[ "$exit_code" -eq 0 ]]; then
        echo "PASS"
        return
    fi
    # A killed-on-timeout run has no trustworthy verdict, whatever partial summary it printed.
    if [[ "$exit_code" -eq 124 || "$exit_code" -eq 137 ]]; then
        echo "CRASH"
        return
    fi
    # The LAST summary is the run's: a spec that runs node --test in a child leaks that child's summary first.
    if [[ "$output" =~ ℹ\ fail\ [0-9]+ ]]; then
        local _fails=${output##*ℹ fail }
        _fails=${_fails%%[!0-9]*}
        if [[ "$_fails" -gt 0 ]]; then echo "FAIL"; else echo "PASS"; fi
        return
    fi
    # Bash test helpers' own summary ("=== summary: N passed, M failed ===", as in the
    # check-red-proof, notify, routine-workspace and check-stale-revert tests). With failures it is a
    # verdict, even when passing lines mention crash strings. With none, a nonzero exit is unexplained.
    if [[ "$output" =~ ===\ summary:\ [0-9]+\ passed,\ ([0-9]+)\ failed\ === ]]; then
        if [[ "${BASH_REMATCH[1]}" -gt 0 ]]; then echo "FAIL"; else echo "CRASH"; fi
        return
    fi
    # rspec's summary ("N examples, M failures"). A load error is reported as "1 error occurred
    # outside of examples": no verdict, whatever the failure count says.
    if [[ "$output" =~ ([0-9]+)\ examples?,\ ([0-9]+)\ failures? && "$output" != *"occurred outside of examples"* ]]; then
        if [[ "${BASH_REMATCH[2]}" -gt 0 ]]; then echo "FAIL"; else echo "CRASH"; fi
        return
    fi
    # minitest's summary ("N runs, M assertions, F failures, E errors, S skips"): any failure or error is a
    # verdict; none with a nonzero exit is unexplained. A load error prints no summary and falls through.
    if [[ "$output" =~ ([0-9]+)\ runs?,\ ([0-9]+)\ assertions?,\ ([0-9]+)\ failures?,\ ([0-9]+)\ errors? ]]; then
        if [[ $((BASH_REMATCH[3] + BASH_REMATCH[4])) -gt 0 ]]; then echo "FAIL"; else echo "CRASH"; fi
        return
    fi
    # vitest summary ("Tests  N failed") with real assertion output is a verdict, even when an
    # assertion message mentions a missing path; load failures never reach here as FAIL.
    if [[ "$output" =~ Tests\ +([0-9]+)\ failed && "${BASH_REMATCH[1]}" -gt 0 \
        && "$output" == *"FAIL "* && ( "$output" == *"AssertionError"* || "$output" == *"expected"* ) \
        && "$output" != *"Failed to load url"* && "$output" != *"Failed to resolve import"* \
        && "$output" != *"ERR_MODULE_NOT_FOUND"* ]]; then
        echo "FAIL"
        return
    fi
    # A bash test helper's own assertion line ("  NOT OK - <what>", matrix/test/shell/lib.sh) at line
    # start is a verdict even when the same output has "command not found": a test calling a helper
    # the slice has not written yet is a genuine red, and the harness kept running to report it.
    if [[ "$output" =~ (^|$'\n')[[:space:]]*NOT\ OK\ -\  ]]; then
        echo "FAIL"
        return
    fi
    if [[ "$output" == *"ERR_MODULE_NOT_FOUND"* || "$output" == *"Cannot find module"* \
        || "$output" == *"ModuleNotFoundError"* || "$output" == *"command not found"* \
        || "$output" == *"No such file or directory"* || "$output" == *"SyntaxError"* ]]; then
        echo "CRASH"
        return
    fi
    if [[ "$output" == *"Failed to load url"* || "$output" == *"Failed to resolve import"* \
        || "$output" == *"Cannot find package"* || "$output" == *"Tests  no tests"* ]]; then
        echo "CRASH"
        return
    fi
    # bun test's own summary (" N fail" + "Ran N tests"), checked after the crash
    # signatures so a module-resolution error under bun still reads as CRASH.
    if [[ "$output" == *"Ran "*" test"* && "$output" =~ (^|$'\n')\ *([0-9]+)\ fail($'\n'|$) ]]; then
        if [[ "${BASH_REMATCH[2]}" -gt 0 ]]; then echo "FAIL"; else echo "PASS"; fi
        return
    fi
    # "FAIL: <what>" is the bash test helper's assertion line (see scan-images.test.sh fail()).
    if [[ "$output" == *"NOT OK"* || "$output" == *"AssertionError"* || "$output" == *"FAILED"* \
        || "$output" == *"FAIL: "* || "$output" == *"failing tests"* || "$output" == *"not ok "* \
        || "$output" == *" failed"* ]]; then
        echo "FAIL"
        return
    fi
    echo "CRASH"
}

# is_legit_red_crash OUTPUT ADDED_FILES... — true if a CRASH result on the
# red side is explained by a module the rev/slice legitimately hasn't
# created yet (matched by basename, with and without extension, appearing
# in the crash text). This is the "test references code that doesn't exist
# yet" case, which IS a valid red state, not a could-not-run.
is_legit_red_crash() {
    local output="$1"; shift
    local f base noext
    for f in "$@"; do
        base="$(basename "$f")"
        noext="${base%.*}"
        if [[ "$output" == *"$base"* || ( -n "$noext" && "$output" == *"$noext"* ) ]]; then
            return 0
        fi
    done
    return 1
}

# ---------------------------------------------------------------------------
# Report accumulation
# ---------------------------------------------------------------------------
EXIT_CODE=2
REPORT_LINES=()

add_report() { REPORT_LINES+=("$1"); }

json_file_entry() {
    # path runner red_status red_note green_status green_note [red_tail green_tail]
    # (tails are the last lines of runner output, kept only for CRASH sides so a
    # could-not-run can be triaged from the log alone.)
    jq -cn --arg path "$1" --arg runner "$2" \
        --arg red_status "$3" --arg red_note "$4" \
        --arg green_status "$5" --arg green_note "$6" \
        --arg red_tail "${7:-}" --arg green_tail "${8:-}" \
        '{path: $path, runner: $runner,
          red: ({status: $red_status, note: $red_note} + (if $red_tail == "" then {} else {tail: $red_tail} end)),
          green: ({status: $green_status, note: $green_note} + (if $green_tail == "" then {} else {tail: $green_tail} end))}'
}

# output_tail OUTPUT — last 6 lines, capped at 600 chars, for the log.
output_tail() { printf '%s' "$1" | tail -n 6 | tail -c 600; }

# is_resolution_crash OUTPUT — the runner died because a module/file it needs
# is absent (the signature of a test written ahead of its implementation).
is_resolution_crash() {
    local o="$1"
    [[ "$o" == *"ERR_MODULE_NOT_FOUND"* || "$o" == *"Cannot find module"* \
        || "$o" == *"ModuleNotFoundError"* || "$o" == *"No such file or directory"* \
        || "$o" == *"Failed to load url"* || "$o" == *"Failed to resolve import"* \
        || "$o" == *"Cannot find package"* || "$o" == *"cannot load such file"* \
        || "$o" == *"No such file"* ]]
}

fail_run() {
    EXIT_CODE=2
    VERDICT="could-not-run"
    add_report "$1"
}

# select_widened T... — echoes the tests test-changed.sh would ADD for the green commit (one per
# line, not in T). Best-effort: any selector failure echoes nothing.
select_widened() {
    local sel="${RED_PROOF_TEST_CHANGED:-$SCRIPT_DIR/test-changed.sh}" out line t
    declare -A in_t=()
    for t in "$@"; do in_t["$t"]=1; done
    [[ "${RED_PROOF_TARGETED:-1}" == 0 || ! -f "$sel" ]] && return 0
    # Rows and maps live in the canonical checkout's e2e/results; a workspace copy is never read.
    out="$(cd "$ROOT_DIR_RESOLVED" && TEST_CHANGED_ROOT="$ROOT_DIR_RESOLVED" \
        TEST_CHANGED_RESULTS_DIR="${TARGETED_TESTS_RESULTS_DIR:-}" timeout 120 bash "$sel" --rev "$GREEN_FILE_REV" --dry-run -- "$@" 2>/dev/null)" || return 0
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]+added[[:space:]]+([^[:space:]]+)[[:space:]]\( ]] || continue
        t="${BASH_REMATCH[1]}"
        [[ -n "${in_t[$t]+x}" ]] && continue
        printf '%s\n' "$t"
    done <<<"$out"
    return 0
}

# ---------------------------------------------------------------------------
# Gather T (test files) and group by pkgRoot
# ---------------------------------------------------------------------------
declare -A PKGROOT_FILES   # pkgroot -> newline-separated list of "path\tcmd"
declare -A PKGROOT_SEEN
declare -A PKGROOT_LINK PKGROOT_SCOPED   # pkgroot -> link paths / "scope<TAB>dir" lines
declare -A PKGROOT_SKIP   # pkgroot -> newline-separated path prefixes excluded from the export
declare -A PKGROOT_EXTRA   # pkgroot -> newline-separated extra roots to materialize as siblings

collect_t() {
    local from="$1" to="$2" line status path runner pkgroot cmd
    while IFS=$'\t' read -r status path; do
        [[ -z "$path" ]] && continue
        [[ "$status" == A || "$status" == M ]] || continue
        if ! runner="$(find_runner "$path")"; then
            # Only test-looking paths are coverage gaps; every other changed file
            # (source, docs, config) is expected to have no runner and would
            # drown the log's `uncovered` list if recorded.
            if looks_like_test "$path"; then
                echo "check-red-proof.sh: NOTE — no runner matched '$path'; skipping it (it will not count toward T). If it is a test, add a runner entry to $RUNNERS_FILE" >&2
                UNCOVERED+=("$path")
            fi
            continue
        fi
        pkgroot="${runner%%$'\t'*}"
        cmd="${runner#*$'\t'}"
        PKGROOT_FILES["$pkgroot"]+="${path}"$'\t'"${cmd}"$'\n'
        PKGROOT_SEEN["$pkgroot"]=1
        # Union over every test file in the pkgRoot: one export serves them all, so
        # a later file whose rule has no extraRoots must not drop an earlier file's.
        PKGROOT_EXTRA["$pkgroot"]="$(printf '%s\n%s\n' "${PKGROOT_EXTRA[$pkgroot]:-}" "$(runner_extra_roots "$path")" | sed '/^$/d' | sort -u)"
        PKGROOT_SKIP["$pkgroot"]="$(runner_skip "$path")"
        PKGROOT_LINK["$pkgroot"]="$(runner_link "$path")"
        PKGROOT_SCOPED["$pkgroot"]="$(runner_scoped "$path")"
    done < <(diff_paths "$from" "$to" "." "AM")
}

if [[ "$MODE" == "slice" ]]; then
    if ! REV_R_ID="$(resolve_rev "$REV_R")" || [[ -z "$REV_R_ID" ]]; then
        echo "check-red-proof.sh: could not resolve --red revision '$REV_R'" >&2
        add_cause "setup-error" "unresolvable --red revision: $REV_R"
        exit 2
    fi
    if ! REV_G_ID="$(resolve_rev "$REV_G")" || [[ -z "$REV_G_ID" ]]; then
        echo "check-red-proof.sh: could not resolve --green revision '$REV_G'" >&2
        add_cause "setup-error" "unresolvable --green revision: $REV_G"
        exit 2
    fi
    REV_R_PARENT_ID="$(resolve_rev "${REV_R_ID}-")"
    collect_t "$REV_R_PARENT_ID" "$REV_R_ID"
    RED_LOG_REV="$REV_R_ID"; GREEN_LOG_REV="$REV_G_ID"
    RED_BASE_REV="$REV_R_ID"
    RED_FILE_REV="$REV_R_ID"     # version of T to run on the red side
    GREEN_BASE_REV="$REV_G_ID"
    GREEN_FILE_REV="$REV_G_ID"   # version of T to run on the green side
    ADDED_FROM="$REV_R_ID"
    ADDED_TO="$REV_G_ID"
else
    if ! REV_ID="$(resolve_rev "$REV_SINGLE")" || [[ -z "$REV_ID" ]]; then
        echo "check-red-proof.sh: could not resolve revision '$REV_SINGLE'" >&2
        add_cause "setup-error" "unresolvable revision: $REV_SINGLE"
        exit 2
    fi
    PARENT_ID="$(resolve_rev "${REV_ID}-")"
    if [[ -z "$PARENT_ID" ]]; then
        echo "check-red-proof.sh: could not resolve parent of '$REV_SINGLE'" >&2
        add_cause "setup-error" "unresolvable parent of: $REV_SINGLE"
        exit 2
    fi
    collect_t "$PARENT_ID" "$REV_ID"
    RED_LOG_REV="$PARENT_ID"; GREEN_LOG_REV="$REV_ID"
    [[ "$RED_ONLY" -eq 1 ]] && GREEN_LOG_REV=""   # no green side, so no slice-style per-change record
    RED_BASE_REV="$PARENT_ID"    # tree to overlay T onto
    RED_FILE_REV="$REV_ID"       # version of T to overlay (rev's own)
    GREEN_BASE_REV="$REV_ID"
    GREEN_FILE_REV="$REV_ID"
    ADDED_FROM="$PARENT_ID"
    ADDED_TO="$REV_ID"
fi

if [[ -z "${PKGROOT_SEEN[*]+x}" ]]; then
    if [[ "$ALLOW_NO_TESTS" -eq 1 ]]; then
        VERDICT="no-tests-allowed"
        EXIT_CODE=0
        add_report "NO-TESTS: no matching test files changed — allowed via --allow-no-tests"
    else
        VERDICT="no-tests"
        EXIT_CODE=2
        add_cause "no-tests" "${#UNCOVERED[@]} uncovered path(s)"
        add_report "NO-TESTS: no changed path matched a runner in this revision/slice"
        for _p in "${UNCOVERED[@]+"${UNCOVERED[@]}"}"; do
            add_report "  uncovered: $_p"
        done
        if [[ "${#UNCOVERED[@]}" -gt 0 ]]; then
            add_report "  fix: if any of these are tests, add a runner entry for them to $RUNNERS_FILE"
        fi
    fi
else
    # Every non-test file the slice adds, anywhere in the repo (T's own paths excluded).
    declare -A all_t_paths=()
    for _pk in "${!PKGROOT_FILES[@]}"; do
        while IFS=$'\t' read -r _tp _tc; do
            [[ -n "$_tp" ]] && all_t_paths["$_tp"]=1
        done <<<"${PKGROOT_FILES[$_pk]}"
    done
    all_added_files=()
    while IFS=$'\t' read -r _st _ap; do
        [[ -z "$_ap" ]] && continue
        [[ -n "${all_t_paths[$_ap]+x}" ]] && continue
        all_added_files+=("$_ap")
    done < <(diff_paths "$ADDED_FROM" "$ADDED_TO" "." "A")

    WIDENED=()
    if [[ "$RED_ONLY" -eq 0 ]]; then
        while IFS= read -r _w; do [[ -n "$_w" ]] && WIDENED+=("$_w"); done < <(select_widened "${!all_t_paths[@]}")
    fi

    # Widened tests run inside their package's export too, so their runner's extraRoots must be
    # materialized as well; otherwise a widened test that reads scripts/lib fails on an export
    # that lacks it (a false REGRESSION, not a real one).
    for _w in "${WIDENED[@]+"${WIDENED[@]}"}"; do
        _wr="$(find_runner "$_w")" || continue
        _wpkg="${_wr%%$'\t'*}"
        PKGROOT_EXTRA["$_wpkg"]="$(printf '%s\n%s\n' "${PKGROOT_EXTRA[$_wpkg]:-}" "$(runner_extra_roots "$_w")" | sed '/^$/d' | sort -u)"
    done

    ANY_RUNNER_ERROR=0
    ANY_RED_FAILED_TO_PROVE=0
    ANY_GREEN_STILL_RED=0
    GREEN_BEFORE_PATHS=()
    RED_PROVEN_PATHS=()

    for pkgroot in "${!PKGROOT_FILES[@]}"; do
        # T's own paths for this pkgroot — excluded from the "legitimately
        # missing" candidate set below, since a crash's own stack trace
        # naturally mentions the failing test file's own name and would
        # otherwise self-match as a false "legitimate red".
        declare -A t_paths_here=()
        while IFS=$'\t' read -r tp _tcmd; do
            [[ -z "$tp" ]] && continue
            t_paths_here["$tp"]=1
        done <<<"${PKGROOT_FILES[$pkgroot]}"

        added_files_raw="$(diff_paths "$ADDED_FROM" "$ADDED_TO" "$pkgroot" "A")"
        added_files=()
        while IFS=$'\t' read -r st p; do
            [[ -z "$p" ]] && continue
            [[ -n "${t_paths_here[$p]+x}" ]] && continue
            added_files+=("$p")
        done <<<"$added_files_raw"
        unset t_paths_here

        EXPORT_SKIP="${PKGROOT_SKIP[$pkgroot]:-}"
        red_dest="$TMPDIR_RP/red/$pkgroot"
        green_dest="$TMPDIR_RP/green/$pkgroot"
        mkdir -p "$red_dest" "$green_dest"

        if ! materialize_pkg "$RED_BASE_REV" "$pkgroot" "$red_dest"; then
            add_cause "export-failed" "$pkgroot @ $RED_BASE_REV"
            fail_run "COULD-NOT-RUN: failed to export '$pkgroot' @ $RED_BASE_REV"
            ANY_RUNNER_ERROR=1
            continue
        fi
        if [[ "$RED_ONLY" -eq 0 ]] && ! materialize_pkg "$GREEN_BASE_REV" "$pkgroot" "$green_dest"; then
            add_cause "export-failed" "$pkgroot @ $GREEN_BASE_REV"
            fail_run "COULD-NOT-RUN: failed to export '$pkgroot' @ $GREEN_BASE_REV"
            ANY_RUNNER_ERROR=1
            continue
        fi

        # Extra roots: sibling trees (same layout as the repo) once per group.
        extra_failed=0
        while IFS= read -r xroot; do
            [[ -z "$xroot" ]] && continue
            for side in "${SIDES[@]}"; do
                if [[ "$side" == red ]]; then xrev="$RED_BASE_REV"; else xrev="$GREEN_BASE_REV"; fi
                xdest="$TMPDIR_RP/$side/$xroot"
                if ! materialize_pkg "$xrev" "$xroot" "$xdest" || [[ -z "$(find "$xdest" -type f -print -quit 2>/dev/null)" ]]; then
                    add_cause "extra-root-failed" "$xroot @ $xrev"
                    fail_run "COULD-NOT-RUN: failed to export extra root '$xroot' @ $xrev"
                    ANY_RUNNER_ERROR=1
                    extra_failed=1
                    break 2
                fi
            done
        done <<<"${PKGROOT_EXTRA[$pkgroot]:-}"
        [[ "$extra_failed" -eq 1 ]] && continue

        live_pkg_dir="$ROOT_DIR_RESOLVED/$pkgroot"
        build_node_modules "$live_pkg_dir" "$red_dest" "${PKGROOT_SCOPED[$pkgroot]:-}"
        [[ "$RED_ONLY" -eq 0 ]] && build_node_modules "$live_pkg_dir" "$green_dest" "${PKGROOT_SCOPED[$pkgroot]:-}"
        # Export roots mirror the repo layout (red/<pkgroot>), so repo-relative links apply at red/.
        dep_missing=""
        for side in "${SIDES[@]}"; do
            if ! dep_missing="$(link_deps "$ROOT_DIR_RESOLVED" "$TMPDIR_RP/$side" "$pkgroot" "${PKGROOT_LINK[$pkgroot]:-}")"; then
                add_cause "deps-missing" "$dep_missing"
                fail_run "COULD-NOT-RUN: dependencies not installed at $dep_missing"
                ANY_RUNNER_ERROR=1
                break
            fi
        done
        [[ -n "$dep_missing" ]] && continue

        while IFS=$'\t' read -r path cmd; do
            [[ -z "$path" ]] && continue
            relpath="$(pkg_relpath "$path" "$pkgroot")"

            # Overlay this file's red-side content (only matters/differs in
            # single-commit mode; in slice mode RED_FILE_REV == RED_BASE_REV
            # so this is a no-op re-write of what's already there).
            if ! overlay_file "$RED_FILE_REV" "$path" "$pkgroot" "$red_dest"; then
                add_cause "file-missing" "$path @ $RED_FILE_REV"
                fail_run "COULD-NOT-RUN: '$path' does not exist at $RED_FILE_REV"
                ANY_RUNNER_ERROR=1
                continue
            fi
            if [[ "$RED_ONLY" -eq 0 ]] && ! overlay_file "$GREEN_FILE_REV" "$path" "$pkgroot" "$green_dest"; then
                add_cause "file-missing" "$path @ $GREEN_FILE_REV"
                fail_run "COULD-NOT-RUN: '$path' does not exist at $GREEN_FILE_REV"
                ANY_RUNNER_ERROR=1
                continue
            fi

            run_cmd "$cmd" "$red_dest" "$relpath"
            red_rc="$RUN_CMD_RC" red_out="$RUN_CMD_OUT"
            red_status="$(classify_result "$red_rc" "$red_out")"
            red_note=""
            if [[ "$red_status" == "CRASH" ]]; then
                if is_legit_red_crash "$red_out" "${added_files[@]}"; then
                    red_status="FAIL"
                    red_note="new-file-red: crash names a file added later — legitimate red"
                else
                    red_note="runner crashed without producing a test verdict"
                fi
            fi

            green_out=""
            if [[ "$RED_ONLY" -eq 1 ]]; then
                green_status="SKIP"; green_note="not run (--red-only)"
                # A test-only red commit usually fails by importing code the slice has not written
                # yet; with no green side to confirm it, a module-resolution crash is accepted as red.
                if [[ "$red_status" == "CRASH" ]] && is_resolution_crash "$red_out"; then
                    red_status="FAIL"
                    red_note="new-file-red: resolution crash on a test-only red commit"
                fi
            else
                run_cmd "$cmd" "$green_dest" "$relpath"
                green_rc="$RUN_CMD_RC" green_out="$RUN_CMD_OUT"
                green_status="$(classify_result "$green_rc" "$green_out")"
                green_note=""
                [[ "$green_status" == "CRASH" ]] && green_note="runner crashed without producing a test verdict"
            fi

            # A resolution crash on red that goes away on green, in a slice that
            # adds non-test files, is red by construction (the test imports code
            # that does not exist yet) even when the crash text does not name the
            # added file (renamed imports, directories, bash `source`, ruby require…).
            # Green must PASS, so a genuinely broken runner (which crashes on both
            # sides) is still could-not-run.
            if [[ "$red_status" == "CRASH" && "$green_status" == "PASS" && "${#all_added_files[@]}" -gt 0 ]] \
                && is_resolution_crash "$red_out"; then
                red_status="FAIL"
                red_note="new-file-red: resolution crash on red, green passes, slice adds ${#all_added_files[@]} non-test file(s)"
            fi

            red_tail="" green_tail=""
            [[ "$red_status" == "CRASH" ]] && red_tail="$(output_tail "$red_out")"
            [[ "$green_status" == "CRASH" ]] && green_tail="$(output_tail "$green_out")"
            JSON_FILES+=("$(json_file_entry "$path" "$cmd" "$red_status" "$red_note" "$green_status" "$green_note" "$red_tail" "$green_tail")")

            if [[ "$red_status" == "CRASH" || "$green_status" == "CRASH" ]]; then
                add_report "COULD-NOT-RUN $path: red=$red_status ($red_note) green=$green_status ($green_note)"
                [[ "$red_status" == "CRASH" ]] && add_cause "runner-crash-red" "$path: $(output_tail "$red_out" | tail -n 2 | tr '\n' ' ')"
                [[ "$green_status" == "CRASH" ]] && add_cause "runner-crash-green" "$path: $(output_tail "$green_out" | tail -n 2 | tr '\n' ' ')"
                ANY_RUNNER_ERROR=1
                continue
            fi

            if [[ "$red_status" == "PASS" ]]; then
                GREEN_BEFORE_PATHS+=("$path")   # judged after the loops: Red-proof-exempt may excuse it
            elif [[ "$red_status" == "FAIL" && "$green_status" == "PASS" ]]; then
                RED_PROVEN_PATHS+=("$path")
            fi
            if [[ "$green_status" == "FAIL" ]]; then
                add_report "STILL-RED $path: still failing on the post-change tree"
                ANY_GREEN_STILL_RED=1
            fi
            if [[ "$red_status" == "FAIL" && "$green_status" == "PASS" ]]; then
                add_report "OK $path: red before, green after"
            elif [[ "$RED_ONLY" -eq 1 && "$red_status" == "FAIL" ]]; then
                add_report "OK $path: red on the parent tree (--red-only)"
            fi
        done <<<"${PKGROOT_FILES[$pkgroot]}"

        # Widened tests of this package: green-side regression checks only.
        for wpath in "${WIDENED[@]+"${WIDENED[@]}"}"; do
            wrunner="$(find_runner "$wpath")" || continue
            [[ "${wrunner%%$'\t'*}" == "$pkgroot" ]] || continue
            overlay_file "$GREEN_FILE_REV" "$wpath" "$pkgroot" "$green_dest" || continue
            run_cmd "${wrunner#*$'\t'}" "$green_dest" "$(pkg_relpath "$wpath" "$pkgroot")"
            case "$(classify_result "$RUN_CMD_RC" "$RUN_CMD_OUT")" in
                PASS) add_report "REGRESSION-OK $wpath: selected by test-changed, passes on the post-change tree" ;;
                FAIL) add_report "REGRESSION $wpath: selected by test-changed, fails on the post-change tree"
                      ANY_GREEN_STILL_RED=1 ;;
                *)    add_report "COULD-NOT-RUN $wpath: selected by test-changed, runner crashed on the post-change tree"
                      add_cause "runner-crash-green" "$wpath (widened): $(output_tail "$RUN_CMD_OUT" | tail -n 2 | tr '\n' ' ')"
                      ANY_RUNNER_ERROR=1 ;;
            esac
        done
    done

    if [[ "${#GREEN_BEFORE_PATHS[@]}" -gt 0 ]]; then
        # shellcheck source=lib/red-proof-exempt.sh
        source "$SCRIPT_DIR/lib/red-proof-exempt.sh"
        for _gb in "${GREEN_BEFORE_PATHS[@]}"; do
            if [[ "$RED_ONLY" -eq 1 ]]; then _exempt=exempt_red_only; else _exempt=exempt_green_before; fi
            if _why="$($_exempt "$_gb")"; then
                add_report "EXEMPT $_gb: $_why"
            else
                add_report "GREEN-BEFORE $_gb: passed on the pre-change tree — proves nothing"
                add_report "EXEMPT-REFUSED $_gb: $_why"
                ANY_RED_FAILED_TO_PROVE=1
            fi
        done
    fi

    if [[ "$ANY_RUNNER_ERROR" -eq 1 ]]; then
        VERDICT="could-not-run"
        EXIT_CODE=2
    elif [[ "$ANY_RED_FAILED_TO_PROVE" -eq 1 || "$ANY_GREEN_STILL_RED" -eq 1 ]]; then
        VERDICT="fail"
        EXIT_CODE=1
    else
        VERDICT="pass"
        EXIT_CODE=0
    fi
    if [[ "$RED_ONLY" -eq 1 ]]; then VERDICT="red-only-$VERDICT"; fi
fi

# --red-only leaves <record dir>/red-only/<change id>.json for red-proof-audit.sh --red-commits (merge-now,
# slice-done). Written for a verdict (pass/fail/no-tests), never for could-not-run: that stays unproven.
if [[ "$MODE" == red-only ]]; then
    case "$VERDICT" in
        red-only-pass|red-only-fail|no-tests|no-tests-allowed)
            # shellcheck source=lib/red-only-record.sh
            source "$SCRIPT_DIR/lib/red-only-record.sh"
            _ro_dir="$(red_only_dir)"
            if mkdir -p "$_ro_dir" 2>/dev/null; then
                jq -cn --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg rev "$REV_ID" --arg cid "$(red_only_change_id "$REV_ID")" \
                    --arg verdict "$VERDICT" --arg sha "$(red_only_specs_sha "$REV_ID")" \
                    '{ts: $ts, rev: $rev, changeId: $cid, verdict: $verdict, specsSha: $sha}' \
                    > "$_ro_dir/$(red_only_change_id "$REV_ID").json" 2>/dev/null || true
            fi ;;
    esac
fi

# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------
if [[ "$JSON_OUT" -eq 1 ]]; then
    files_json="[$(IFS=,; echo "${JSON_FILES[*]:-}")]"
    [[ "${#JSON_FILES[@]}" -eq 0 ]] && files_json="[]"
    jq -n --arg mode "$MODE" --arg verdict "$VERDICT" --argjson exitCode "$EXIT_CODE" \
        --argjson files "$files_json" \
        --arg reportOnly "$REPORT_ONLY" \
        '{mode: $mode, verdict: $verdict, exitCode: $exitCode, reportOnly: ($reportOnly == "1"), files: $files}'
else
    echo "check-red-proof.sh: mode=$MODE verdict=$VERDICT"
    for line in "${REPORT_LINES[@]:-}"; do
        [[ -z "$line" ]] && continue
        echo "  $line"
    done
fi

# Runtime state (the verdict log) is written by log_verdict from the EXIT trap
# above, deliberately outside the repo. The old default
# ($SCRIPT_DIR/../prod-infra/red-proof-log.jsonl) was a tracked file resolved
# relative to whichever copy of this script ran, so every session's gate run
# appended to the shared checkout's never-committed working copy or to its own
# commit, and two concurrent runs conflicted default@ — blocking every
# session's merges (41 alerts in the week to 2026-10-07). One absolute
# location means one durable history and nothing for jj to merge.

if [[ "$REPORT_ONLY" -eq 1 ]]; then
    exit 0
fi
exit "$EXIT_CODE"
