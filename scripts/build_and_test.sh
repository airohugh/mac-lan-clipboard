#!/usr/bin/env bash
# Zero-dependency swiftc build & standalone unit-test runner.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PKG_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
if [ -n "${OUT_DIR:-}" ]; then
  mkdir -p "$OUT_DIR"
else
  OUT_DIR="$(mktemp -d "${TMPDIR:-/tmp}/lan-clipboard-build.XXXXXX")"
  chmod 700 "$OUT_DIR"
fi
CACHE_DIR="$OUT_DIR/module-cache"
mkdir -p "$CACHE_DIR"

MODE="${1:-all}" # build | test | all
ARCH="${ARCH:-$(uname -m)}"
MACOS_VER="${MACOS_VER:-$(sw_vers -productVersion | awk -F. '{print $1"."$2}')}"
TARGET="${TARGET:-${ARCH}-apple-macosx${MACOS_VER}}"

CORE_SOURCES=("$PKG_DIR"/Sources/LanClipboardCore/*.swift)
CLI_MAIN="$PKG_DIR/Sources/LanClipboardCLI/main.swift"

build_core() {
  swiftc -O -whole-module-optimization -module-cache-path "$CACHE_DIR" -target "$TARGET" \
    -module-name LanClipboardCore \
    -emit-module -emit-object \
    -emit-module-path "$OUT_DIR/LanClipboardCore.swiftmodule" \
    -o "$OUT_DIR/LanClipboardCore.o" \
    "${CORE_SOURCES[@]}"
}

if [ "$MODE" = "build" ] || [ "$MODE" = "all" ]; then
  echo "==> Building standalone release binary ($TARGET): $OUT_DIR/lan-clipboard"
  build_core
  swiftc -O -module-cache-path "$CACHE_DIR" -target "$TARGET" \
    -I "$OUT_DIR" \
    "$OUT_DIR/LanClipboardCore.o" \
    "$CLI_MAIN" \
    -o "$OUT_DIR/lan-clipboard"
  ls -lh "$OUT_DIR/lan-clipboard"
  otool -l "$OUT_DIR/lan-clipboard" | grep -A 3 "LC_BUILD_VERSION" || true
fi

if [ "$MODE" = "test" ] || [ "$MODE" = "all" ]; then
  echo "==> Building & running standalone Swift unit tests"
  if [ "$MODE" = "test" ]; then
    build_core
  fi
  swiftc -O -module-cache-path "$CACHE_DIR" -target "$TARGET" \
    -I "$OUT_DIR" \
    "$OUT_DIR/LanClipboardCore.o" \
    "$PKG_DIR/Tests/StandaloneRunner/main.swift" \
    -o "$OUT_DIR/lan-clipboard-tests"
  "$OUT_DIR/lan-clipboard-tests"
fi
