#!/bin/bash
# Draws every image README.md and docs/ show, into docs/img, from sample data: scripts/readme-images.sh
#   icon.png                            the app icon, 256 px, from icon.swift
#   hero-{light,dark}.jpg               the menu bar item over three panels, 1800 px wide: a JPEG, a third of the PNG
#   menu-bar-{light,dark}.png           the menu bar item in each state, with what it means
#   <panel>-{light,dark}.png            the README's and the guide's screenshots, 600 px wide
#   <panel>-light.png                   the guide's other screenshots, light only
#   social-preview.png                  GitHub's social preview, 1280x640: the icon, the name, a line and the Overview panel
# Rerun it after a UI change that alters what one of them shows. preview.swift --readme draws each at its final size:
# resizing afterwards blurs the text and makes the PNGs larger. Only macOS's own tools: nothing to install.
# The social preview is uploaded by hand: repository Settings > General > Social preview.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$(cd "$PROJECT_DIR/.." && pwd)/docs/img"
BOTH=(overview energy battery history processes settings-general settings-fans)
LIGHT=(overview-by-hand call-ask settings-processes settings-about first-launch-approval)
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

"$PROJECT_DIR/scripts/icon.sh" icns "$WORK/AppIcon.icns"
iconutil -c iconset "$WORK/AppIcon.icns" -o "$WORK/AppIcon.iconset"
FAN_MONITOR_ICON="$WORK/AppIcon.iconset/icon_512x512@2x.png" "$PROJECT_DIR/scripts/preview.sh" "$WORK/renders" --readme --locale en >/dev/null

mkdir -p "$OUT"
cp "$WORK/AppIcon.iconset/icon_256x256.png" "$OUT/icon.png"
cp "$WORK/renders/social-preview.png" "$OUT/"
for scheme in light dark; do
  sips -s format jpeg -s formatOptions 78 "$WORK/renders/hero-$scheme.png" --out "$OUT/hero-$scheme.jpg" >/dev/null
  for name in menu-bar "${BOTH[@]}"; do cp "$WORK/renders/$name-$scheme.png" "$OUT/"; done
done
for name in "${LIGHT[@]}"; do cp "$WORK/renders/$name-light.png" "$OUT/"; done

# Exactly this set is committed: name anything else in docs/img, so a leftover is never published by mistake.
EXPECTED="$(printf '%s\n' icon.png social-preview.png hero-{light,dark}.jpg menu-bar-{light,dark}.png \
  "${BOTH[@]/%/-light.png}" "${BOTH[@]/%/-dark.png}" "${LIGHT[@]/%/-light.png}" | sort)"
EXTRA="$(cd "$OUT" && ls | sort | comm -13 <(echo "$EXPECTED") -)"
[[ -z "$EXTRA" ]] || echo "readme-images.sh: not drawn by this script, delete or add it: $EXTRA" >&2
du -ch "$OUT"/* | tail -1 | sed "s|total|in $OUT|"
