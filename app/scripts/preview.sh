#!/bin/bash
# Renders the views to PNG without launching the app: scripts/preview.sh OUTPUT-FOLDER [--live]
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT="${1:?usage: preview.sh OUTPUT-FOLDER}"
mkdir -p "$PROJECT_DIR/.build"
# Everything but the app entry point and the SMC: the views only need the model.
SOURCES=()
for file in "$PROJECT_DIR"/Sources/FanMonitor/*.swift; do
  case "$(basename "$file")" in FanMonitorApp.swift|SMCReader.swift|MonitorStore.swift) ;; *) SOURCES+=("$file") ;; esac
done
swiftc -parse-as-library -swift-version 6 "${SOURCES[@]}" "$PROJECT_DIR/scripts/preview.swift" -o "$PROJECT_DIR/.build/preview"
"$PROJECT_DIR/.build/preview" "$OUTPUT" "${@:2}"
