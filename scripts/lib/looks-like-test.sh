# looks-like-test.sh — sourced by check-red-proof.sh and red-proof-audit.sh.
# looks_like_test PATH — true for paths that are plausibly tests (*.test.*,
# *_spec.rb, test_*.py, *Tests.swift, anything under test/tests/spec/__tests__).
# Docs (*.md, including *.ai.md) are never tests.
looks_like_test() {
    local p="$1"
    [[ "$p" == *.md ]] && return 1
    # A dotfile (.gitignore, .env, .gitkeep) is config: no test runner collects one, so it is never a spec.
    [[ "${p##*/}" == .* ]] && return 1
    # A Python module under test/ is a spec only when pytest would collect it (test_*.py, *_test.py); fake_*.py,
    # runner.py, __init__.py there are harness helpers that no red-only run can fail.
    if [[ "$p" == *.py ]]; then
        local b="${p##*/}"
        [[ "$b" == test_*.py || "$b" == *_test.py ]]
        return
    fi
    [[ "$p" =~ (^|/)(test|tests|__tests__|spec|specs)/ \
        || "$p" =~ [._-](test|spec)\.[A-Za-z0-9]+$ \
        || "$p" =~ (^|/)test[_-][^/]*$ \
        || "$p" =~ Tests?\.[A-Za-z]+$ \
        || "$p" =~ _spec\.rb$ ]]
}
