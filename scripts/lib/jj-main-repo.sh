#!/usr/bin/env bash
# Sourced helper: resolve the main jj repo behind a (possibly secondary) workspace.
# A secondary workspace's .jj/repo is a FILE holding a relative path to the main
# repo's .jj/repo directory. This is the one place that knows that layout.
#
# jj_main_repo_dir <workspace-root>
#   Prints the main repo's root directory (the one containing .jj) and returns 0.
#   Prints nothing and returns 1 when <root> is a main repo itself (.jj/repo is a
#   directory) or the pointer cannot be followed.
jj_main_repo_dir() {
    local root="$1" m
    [[ -f "$root/.jj/repo" ]] || return 1
    m="$(cd "$root/.jj" && cd "$(cat repo)" 2>/dev/null && pwd -P)" || return 1
    [[ -n "$m" ]] || return 1
    dirname "$(dirname "$m")"
}
