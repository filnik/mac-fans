#!/bin/bash
# Measures the CPU one refresh of the ring files costs the app, whole files against new records only, on rings it
# writes itself in a temporary folder: no app, no daemon. scripts/ring-bench.sh
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
BIN="$PROJECT_DIR/.build/ring-bench"
mkdir -p "$BIN"
swiftc -O -parse-as-library -swift-version 6 "$PROJECT_DIR/Sources/FanMonitor/RingFiles.swift" \
  "$PROJECT_DIR/scripts/ring-bench.swift" -o "$BIN/ring-bench"
"$BIN/ring-bench"
