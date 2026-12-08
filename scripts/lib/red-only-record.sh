# red-only-record.sh — sourced by check-red-proof.sh (writer) and red-proof-audit.sh (reader).
# A `check-red-proof.sh --red-only <rev>` pass is stored as <record dir>/red-only/<change id>.json
# together with a hash of the spec files it proved red. Keyed by CHANGE id plus content hash, not
# commit id: `jj describe` and the merge-time rebase rewrite commit ids but leave the specs alone,
# while an edited spec changes the hash and must be proven red again.
# All functions run inside the repo (cwd) and only read it (--ignore-working-copy).
_ROR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=looks-like-test.sh
source "$_ROR_DIR/looks-like-test.sh"

# red_only_dir — directory of the red-only records (honours the same env as the verdict log).
red_only_dir() {
    local log="${RED_PROOF_LOG:-${RED_PROOF_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/rule-toolkit}/red-proof-log.jsonl}"
    printf '%s/red-only' "${RED_PROOF_RECORD_DIR:-$(dirname "$log")/red-proof}"
}

# red_only_change_id REV — the stable change id of REV.
red_only_change_id() {
    jj log --ignore-working-copy --no-graph -r "$1" -T 'change_id' 2>/dev/null | head -n1
}

# red_only_specs REV — "STATUS<TAB>path" for every added/modified test-looking file in REV.
red_only_specs() {
    local line st path
    while IFS= read -r line; do
        st="${line%% *}"; path="${line#* }"
        [[ "$st" == A || "$st" == M ]] || continue
        looks_like_test "$path" && printf '%s\t%s\n' "$st" "$path"
    done < <(jj diff --ignore-working-copy --summary -r "$1" 2>/dev/null)
    return 0
}

# red_only_specs_sha REV — sha256 over the (path, content) of REV's added/modified spec files.
red_only_specs_sha() {
    local rev="$1" st path
    while IFS=$'\t' read -r st path; do
        [[ -n "$path" ]] || continue
        printf '%s\0' "$path"
        jj file show --ignore-working-copy -r "$rev" -- "root-file:\"$path\"" 2>/dev/null
    done < <(red_only_specs "$rev" | sort -t$'\t' -k2) | sha256sum | cut -d' ' -f1
}
