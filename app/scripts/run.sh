#!/bin/bash
# Builds Fan Monitor and packages it as dist/Fan Monitor.app, without fancurve inside (that is release.sh; from
# source the service comes from ../install.sh). Pass --open to launch it. It shares the bundle id of the installed app:
# if that one is running, the new copy hands over to it and quits (SingleInstance), so quit the installed one first.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$PROJECT_DIR/scripts/bundle.sh"
APP="$PROJECT_DIR/dist/Fan Monitor.app"
swift build -c release --package-path "$PROJECT_DIR"
BINARY_DIR="$(swift build -c release --package-path "$PROJECT_DIR" --show-bin-path)"

make_bundle "$APP" "$BINARY_DIR/FanMonitor"
SIGN=(--sign -)
sign_sparkle "$APP"
codesign --force --options runtime --sign - "$APP"
verify_update_bundle "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--open" ]]; then
  # With or without arguments: the copy a language change starts carries one (SingleInstance.replacingArgument).
  pkill -f "^$APP/Contents/MacOS/FanMonitor( |$)" || true
  open "$APP"
fi
