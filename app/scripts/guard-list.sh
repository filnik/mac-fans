#!/bin/bash
# What the memory guard sees now, as `memguard.py --list` prints it: scripts/guard-list.sh [SECONDS] [--any-command]
# A dry run: it reads the processes once a second for SECONDS (default 1) and stops nothing.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$PROJECT_DIR/.build"
swiftc -parse-as-library -swift-version 6 -O "$PROJECT_DIR"/Sources/FanMonitor/{MemoryGuard,GuardSampler,ProcessArguments}.swift \
  "$PROJECT_DIR/scripts/guard-list.swift" -o "$PROJECT_DIR/.build/guard-list"
"$PROJECT_DIR/.build/guard-list" "$@"
