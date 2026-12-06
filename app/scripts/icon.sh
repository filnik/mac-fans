#!/bin/bash
# Draws the app icon and the dmg background from scripts/icon.swift, offline and the same on every run:
#   scripts/icon.sh icns OUTPUT.icns            AppIcon.icns, every size from 16 to 512 at @1x and @2x
#   scripts/icon.sh background OUTPUT.tiff      the dmg window's background, @1x and @2x in one TIFF
# The compiled drawer waits in .build/icon-bin and is built again only when icon.swift or the compiler changes.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SOURCE="$PROJECT_DIR/scripts/icon.swift"
DRAWER="$PROJECT_DIR/.build/icon-bin/icon"
KIND="${1:-}"
OUTPUT="${2:-}"
[[ ( "$KIND" == icns || "$KIND" == background ) && -n "$OUTPUT" ]] || { echo "usage: icon.sh icns|background OUTPUT" >&2; exit 2; }

# The drawer is rebuilt when icon.swift's content or the compiler changes, not by date: a copied or restored source
# keeps an old date. One drawer and its key, replaced in place, so the cache never grows.
KEY="$({ shasum -a 256 < "$SOURCE"; swiftc --version 2>&1; } | shasum -a 256 | cut -d' ' -f1)"
WORK="$(mktemp -d)"
# A failed compile or move leaves no half-built drawer behind.
trap 'rm -rf "$WORK" "$DRAWER.$$"' EXIT
if [[ ! -x "$DRAWER" || "$(cat "$DRAWER.key" 2>/dev/null)" != "$KEY" ]]; then
  mkdir -p "$(dirname "$DRAWER")"
  # Built under another name and moved: a run.sh and a release.sh at the same time never see half a binary.
  swiftc -O -swift-version 6 "$SOURCE" -o "$DRAWER.$$"
  mv -f "$DRAWER.$$" "$DRAWER"
  echo "$KEY" > "$DRAWER.key"
fi

if [[ "$KIND" == icns ]]; then
  "$DRAWER" iconset "$WORK/AppIcon.iconset"
  iconutil -c icns "$WORK/AppIcon.iconset" -o "$WORK/AppIcon.icns"
  mv -f "$WORK/AppIcon.icns" "$OUTPUT"
else
  "$DRAWER" background "$WORK/background"
  # tiffutil says "2 images written" on stderr: shown only when it fails.
  OUT="$(tiffutil -cathidpicheck "$WORK/background/background.png" "$WORK/background/background@2x.png" -out "$WORK/background.tiff" 2>&1)" ||
    { echo "$OUT" >&2; exit 1; }
  mv -f "$WORK/background.tiff" "$OUTPUT"
fi
