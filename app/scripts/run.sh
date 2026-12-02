#!/bin/bash
# Builds Fan Monitor and packages it as dist/Fan Monitor.app. Pass --open to launch it.
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP="$PROJECT_DIR/dist/Fan Monitor.app"
swift build -c release --package-path "$PROJECT_DIR"
BINARY_DIR="$(swift build -c release --package-path "$PROJECT_DIR" --show-bin-path)"

# A local menu bar app: no dock icon, no App Sandbox (a sandboxed app cannot open AppleSMC).
python3 - "$APP" "$BINARY_DIR" <<'PY'
from pathlib import Path
import plistlib
import shutil
import sys

contents = Path(sys.argv[1]) / "Contents"
(contents / "MacOS").mkdir(parents=True, exist_ok=True)
shutil.copy2(Path(sys.argv[2]) / "FanMonitor", contents / "MacOS" / "FanMonitor")
with (contents / "Info.plist").open("wb") as handle:
    plistlib.dump({
        "CFBundleExecutable": "FanMonitor",
        "CFBundleIdentifier": "dev.neednerd.fanmonitor",
        "CFBundleName": "Fan Monitor",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": "0.1.0",
        "CFBundleVersion": "1",
        "LSMinimumSystemVersion": "14.0",
        "LSUIElement": True,
        "NSHighResolutionCapable": True,
    }, handle)
PY

codesign --force --sign - "$APP"
echo "Built $APP"

if [[ "${1:-}" == "--open" ]]; then
  pkill -f "^$APP/Contents/MacOS/FanMonitor$" || true
  open "$APP"
fi
