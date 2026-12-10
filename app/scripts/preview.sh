#!/bin/bash
# Renders the views to PNG without launching the app: scripts/preview.sh OUTPUT-FOLDER [--live|--readme] [--locale en|it|fr|de]
# --readme renders only the documentation's images, at their final size: readme-images.sh puts them in docs/img.
# PREVIEW_ONLY=prefix,prefix renders only the panel shots whose names start with one of them (none of the menu bar or
# whole-Settings images), e.g. PREVIEW_ONLY=overview-limits,history-m1pro; it warns for a prefix no shot has. Empty is
# as if unset. Not with --live or --readme.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${1:?usage: preview.sh OUTPUT-FOLDER [--live|--readme] [--locale en|it|fr|de]}"
shift
LOCALE=en
ARGS=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --locale) LOCALE="${2:?--locale needs a language: en, it, fr or de}"; shift 2 ;;
    *) ARGS+=("$1"); shift ;;
  esac
done
# The binary sits next to the compiled catalog, as the app's does in Contents/Resources: Bundle.main finds it there.
BIN="$PROJECT_DIR/.build/preview-bin"
mkdir -p "$BIN"
rm -rf "$BIN"/*.lproj
xcrun xcstringstool compile "$PROJECT_DIR/Sources/FanMonitor/Localizable.xcstrings" -o "$BIN" >/dev/null
# Everything but the app entry point and the SMC: the views only need the model.
SOURCES=()
for file in "$PROJECT_DIR"/Sources/FanMonitor/*.swift; do
  case "$(basename "$file")" in FanMonitorApp.swift|SparkleController.swift|SMCReader.swift|MonitorStore.swift|CallDetector.swift) ;; *) SOURCES+=("$file") ;; esac
done
swiftc -parse-as-library -swift-version 6 "${SOURCES[@]}" "$PROJECT_DIR/scripts/preview.swift" -o "$BIN/preview"
"$BIN/preview" "$OUTPUT" ${ARGS[@]+"${ARGS[@]}"} -AppleLanguages "($LOCALE)"
