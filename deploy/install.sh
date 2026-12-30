#!/usr/bin/env bash
# Build and install mac-lan-clipboard as a macOS Aqua LaunchAgent.
# Default: install ~/bin/lan-clipboard without loading the LaunchAgent.
# Pass --load to validate config, render the plist, and bootstrap gui/$(id -u).
set -euo pipefail

ROLE="${1:-initiator}"
DO_LOAD="false"
if [ "${2:-}" = "--load" ] || [ "${1:-}" = "--load" ]; then
  DO_LOAD="true"
  if [ "${1:-}" = "--load" ]; then ROLE="initiator"; fi
fi

if [ "$ROLE" != "initiator" ] && [ "$ROLE" != "responder" ]; then
  echo "usage: $0 [initiator|responder] [--load]" >&2
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PKG_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
UID_NUM="$(id -u)"

CONFIG_DIR="$HOME/.config/lan-clipboard"
CONFIG_FILE="${LAN_CLIPBOARD_CONFIG:-$CONFIG_DIR/config.json}"
BIN_DEST="$HOME/bin/lan-clipboard"
PLIST_DEST="$HOME/Library/LaunchAgents/dev.mac-lan-clipboard.plist"

if [ "$DO_LOAD" = "true" ]; then
  if [ ! -f "$CONFIG_FILE" ]; then
    echo "Error: missing $CONFIG_FILE — copy from configs/${ROLE}.config.example.json first." >&2
    exit 1
  fi
  /usr/bin/python3 - "$CONFIG_FILE" "$ROLE" << 'PYEOF'
import json, sys
cfg_path, expected_role = sys.argv[1], sys.argv[2]
with open(cfg_path, "r", encoding="utf-8") as f:
    cfg = json.load(f)
if not isinstance(cfg, dict) or cfg.get("role") != expected_role:
    print(f"Error: config role in {cfg_path} must be '{expected_role}'.", file=sys.stderr)
    sys.exit(1)
PYEOF
fi

mkdir -p "$HOME/bin" "$CONFIG_DIR" "$HOME/Library/Logs" "$HOME/Library/LaunchAgents"
chmod 700 "$CONFIG_DIR"

BUILD_OUT="$(mktemp -d "${TMPDIR:-/tmp}/lan-clipboard-build.XXXXXX")"
chmod 700 "$BUILD_OUT"
trap 'rm -rf "$BUILD_OUT"' EXIT

echo "==> Building release binary..."
OUT_DIR="$BUILD_OUT" bash "$PKG_DIR/scripts/build_and_test.sh" build
BUILD_BIN="$BUILD_OUT/lan-clipboard"
test -x "$BUILD_BIN"

# Stage binary atomically before replacing existing install
TMP_BIN="$HOME/bin/.lan-clipboard.new.$$"
install -m 755 "$BUILD_BIN" "$TMP_BIN"

if [ "$DO_LOAD" != "true" ]; then
  mv -f "$TMP_BIN" "$BIN_DEST"
  echo "==> Installed binary: $BIN_DEST"
  if [ ! -f "$CONFIG_FILE" ]; then
    echo "!! Missing $CONFIG_FILE — copy from configs/${ROLE}.config.example.json and fill in peer details."
  fi
  echo "==> Binary installed (LaunchAgent not loaded). Re-run with --load after disabling other clipboard sync tools."
  exit 0
fi

# Render plist with XML-escaped $HOME before touching the active LaunchAgent
PLIST_TMPL="$SCRIPT_DIR/dev.mac-lan-clipboard.${ROLE}.plist"
TMP_PLIST="$HOME/Library/LaunchAgents/.dev.mac-lan-clipboard.new.$$"
/usr/bin/python3 - "$PLIST_TMPL" "$TMP_PLIST" "$HOME" << 'PYEOF'
import sys
from xml.sax.saxutils import escape
tmpl_path, out_path, home_dir = sys.argv[1], sys.argv[2], sys.argv[3]
with open(tmpl_path, "r", encoding="utf-8") as f:
    content = f.read()
with open(out_path, "w", encoding="utf-8") as f:
    f.write(content.replace("__HOME__", escape(home_dir)))
PYEOF
chmod 644 "$TMP_PLIST"

mv -f "$TMP_BIN" "$BIN_DEST"
mv -f "$TMP_PLIST" "$PLIST_DEST"
echo "==> Installed binary: $BIN_DEST"

launchctl bootout "gui/${UID_NUM}/dev.mac-lan-clipboard" 2>/dev/null || true
launchctl bootstrap "gui/${UID_NUM}" "$PLIST_DEST"
echo "==> Loaded LaunchAgent dev.mac-lan-clipboard in gui/${UID_NUM} (${ROLE})"
