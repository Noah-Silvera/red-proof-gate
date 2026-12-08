# red-proof-gate

A red-first TDD gate for jj repos: proves a slice by running its new tests against the red commit (must fail) and the green commit (must pass), with an audit of the verdict log.

"A test that passes both before and after proves nothing." The gate checks out the red and the green revisions, runs only the tests the slice added, and passes only when they fail on red and pass on green.

```
scripts/check-red-proof.sh --red <rev> --green <rev> [--repo <dir>] [--runners <file>]
scripts/red-proof-audit.sh [--since <iso>]   # summarise the verdict log
```

A runner file (`--runners`) is a JSON array mapping a test-file glob to a command; `{file}` is the test path and the command must exit non-zero on failure:

```json
[{ "match": "*.test.sh", "pkgRoot": ".", "cmd": "bash {file}" }]
```
 Needs `jj`, `jq`. Config: `RULE_TOOLKIT_STATE_DIR` (verdict log `red-proof-log.jsonl`), `RED_PROOF_LOG`.

## Install

```
/plugin marketplace add Noah-Silvera/red-proof-gate
/plugin install red-proof-gate@red-proof-gate
```

Part of the rule-enforcement toolkit for Claude Code (fail closed, block and never rewrite, ratchet baselines, report a bypass instead of using it). MIT licensed.
