# Contributing

This is a personal project; issues and pull requests are welcome, though response times are best-effort.

Before opening a pull request, please verify:
1. `bash scripts/build_and_test.sh all` succeeds on macOS.
2. `for f in deploy/*.sh scripts/*.sh; do bash -n "$f"; done` and `python3 -m py_compile examples/task_pause_integration.py` pass.
3. No real IPs, usernames, keys, or personal paths are introduced.
