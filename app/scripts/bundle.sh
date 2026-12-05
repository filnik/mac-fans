# Sourced by run.sh and release.sh: the one place the version lives, and the bundle both build.
VERSION=0.1.0     # CFBundleShortVersionString, and the name of the dmg
BUILD=1           # CFBundleVersion: raise it at every release
MIN_MACOS=14.0    # as Package.swift; fancurve inside the release is built for it too

# make_bundle APP BINARY: a menu bar app, no dock icon, no App Sandbox (a sandboxed app cannot open AppleSMC).
make_bundle() {
  python3 - "$1" "$2" "$VERSION" "$BUILD" "$MIN_MACOS" <<'PY'
from pathlib import Path
import plistlib
import shutil
import sys

contents = Path(sys.argv[1]) / "Contents"
(contents / "MacOS").mkdir(parents=True, exist_ok=True)
shutil.copy2(sys.argv[2], contents / "MacOS" / "FanMonitor")
with (contents / "Info.plist").open("wb") as handle:
    plistlib.dump({
        "CFBundleExecutable": "FanMonitor",
        "CFBundleIdentifier": "dev.neednerd.fanmonitor",
        "CFBundleName": "Fan Monitor",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": sys.argv[3],
        "CFBundleVersion": sys.argv[4],
        "LSMinimumSystemVersion": sys.argv[5],
        "LSUIElement": True,
        "NSHighResolutionCapable": True,
    }, handle)
PY
}
