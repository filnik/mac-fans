#!/bin/bash
# Builds Fan Monitor and packages it as dist/Fan Monitor.app, without fancurve inside (that is release.sh; from
# source the service comes from ../install.sh). Pass --open to launch it. It shares the bundle id of the installed app:
# if that one is running, the new copy hands over to it and quits (SingleInstance), so quit the installed one first.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
source "$PROJECT_DIR/scripts/bundle.sh"
APP="$PROJECT_DIR/dist/Fan Monitor.app"
# No Sparkle in a local build, which has no updater. fancurve takes commands only from an app under the hardened runtime,
# and that runtime loads a framework only from the app's own team: an ad-hoc signature has none, and dyld would stop the
# app at launch. The link is weak, so the app starts without the framework.
swift build -c release --package-path "$PROJECT_DIR" "${SWIFT_SDK[@]}" -Xlinker -weak_framework -Xlinker Sparkle
BINARY_DIR="$(swift build -c release --package-path "$PROJECT_DIR" --show-bin-path)"

make_bundle "$APP" "$BINARY_DIR/FanMonitor"
rm -rf "$APP/Contents/Frameworks"
otool -l "$APP/Contents/MacOS/FanMonitor" | grep -A2 LC_LOAD_WEAK_DYLIB | grep Sparkle >/dev/null ||
  { echo "run.sh: Sparkle is not linked weakly: this build would not start" >&2; exit 1; }
codesign --force --options runtime --sign - "$APP"
codesign --verify --strict "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--open" ]]; then
  # With or without arguments: the copy a language change starts carries one (SingleInstance.replacingArgument).
  pkill -f "^$APP/Contents/MacOS/FanMonitor( |$)" || true
  open "$APP"
fi
