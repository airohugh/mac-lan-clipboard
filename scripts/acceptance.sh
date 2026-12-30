#!/usr/bin/env bash
# Smoke checks for mac-lan-clipboard.
set -euo pipefail

BIN="${LAN_CLIPBOARD_BIN:-$HOME/bin/lan-clipboard}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PKG_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

echo "=== [1/4] Swift build & unit tests ==="
bash "$PKG_DIR/scripts/build_and_test.sh" all

echo "=== [2/4] Shell syntax check ==="
for f in "$PKG_DIR/deploy/install.sh" "$PKG_DIR/deploy/rollback.sh" "$PKG_DIR/scripts/acceptance.sh" "$PKG_DIR/scripts/build_and_test.sh"; do
  bash -n "$f"
done

echo "=== [3/4] Python example syntax check ==="
/usr/bin/python3 -m py_compile "$PKG_DIR/examples/task_pause_integration.py"

echo "=== [4/4] Live status check (if daemon is loaded) ==="
if [ -x "$BIN" ] && "$BIN" status 2>/dev/null; then
  echo "Daemon is active."
else
  echo "Daemon not loaded yet."
fi
