#!/usr/bin/env bash
# Sourced by check-red-proof.sh: per-repo runners config resolution.
# Needs: SCRIPT_DIR, jj-main-repo.sh sourced, add_cause defined by the caller.
#
# resolve_red_proof_runners <repo-root>
#   Sets RUNNERS_FILE to scripts/red-proof-runners/<name>.json when one matches
#   the repo (main repo name for jj secondary workspaces, else the longest config
#   name that prefixes the directory basename). A nested repo with no matching
#   config is a hard error (exit 2): falling back to root runners reported
#   NO-TESTS for repos the gate never covered.
resolve_red_proof_runners() {
    local root="$1" root_base main_dir main_base="" per_repo="" best="" cfg name
    root_base="$(basename "$root")"
    if main_dir="$(jj_main_repo_dir "$root")"; then main_base="$(basename "$main_dir")"; fi
    if [[ -n "$main_base" && -f "$SCRIPT_DIR/red-proof-runners/$main_base.json" ]]; then
        per_repo="$SCRIPT_DIR/red-proof-runners/$main_base.json"; best="$main_base"
    fi
    for cfg in "$SCRIPT_DIR"/red-proof-runners/*.json; do
        [[ -f "$cfg" ]] || continue
        name="$(basename "$cfg" .json)"
        [[ -n "$per_repo" && "$best" == "$main_base" && -n "$main_base" ]] && break
        if [[ "$root_base" == "$name" || "$root_base" == "$name"-* ]] && [[ ${#name} -gt ${#best} ]]; then
            best="$name"; per_repo="$cfg"
        fi
    done
    if [[ -n "$per_repo" ]]; then
        RUNNERS_FILE="$per_repo"
    elif [[ ! -f "$root/scripts/check-red-proof.sh" && "$root_base" != servers && "$root_base" != servers-* && "$main_base" != servers ]]; then
        echo "check-red-proof.sh: '$root' is a nested repo with no scripts/red-proof-runners/<name>.json matching '$root_base'; the root runners would silently cover nothing. Add a config or pass --runners <file>." >&2
        add_cause "setup-error" "no per-repo runners config for nested repo: $root_base"
        exit 2
    fi
}
