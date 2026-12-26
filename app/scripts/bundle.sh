# Sourced by run.sh and release.sh: the one place the version lives, and the bundle both build.
VERSION=0.1.11    # CFBundleShortVersionString, and the name of the dmg
BUILD=12          # CFBundleVersion: raise it at every release
MIN_MACOS=14.0    # as Package.swift; fancurve inside the release is built for it too
UPDATE_FEED=https://updates.neednerd.dev/fan-monitor/appcast.xml
UPDATE_PUBLIC_KEY="GmHV6BlcejAzeoDD6gID7fcDywLWj4iargkbT+f3fvo="
UPDATE_INTERVAL=21600 # SUScheduledCheckInterval, 6 h: a release reaches users the same day; Sparkle's default is 1 day

# Xcode 27.2's swift build links without -isysroot, and the binary then declares MIN_MACOS as its SDK: this gives it back.
SDK_PATH="$(xcrun --sdk macosx --show-sdk-path)"
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
SWIFT_SDK=(-Xswiftc -Xclang-linker -Xswiftc -isysroot -Xswiftc -Xclang-linker -Xswiftc "$SDK_PATH")

# verify_sdk BINARY: it declares MIN_MACOS as its oldest macOS and SDK_VERSION as its SDK.
verify_sdk() {
  local found
  found="$(xcrun vtool -show-build "$1" | awk '$1 == "minos" || $1 == "sdk" { print $1, $2 }')"
  [[ "$found" == "minos $MIN_MACOS"$'\n'"sdk $SDK_VERSION" ]] ||
    { echo "bundle.sh: $1 declares '${found//$'\n'/, }', not 'minos $MIN_MACOS, sdk $SDK_VERSION'" >&2; return 1; }
}

# The languages of the UI: the catalog's, English first (the source and the fallback).
LANGUAGES=(en it fr de)
CATALOG="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/Sources/FanMonitor/Localizable.xcstrings"
SCRIPTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# make_bundle APP BINARY: a menu bar app, no dock icon, no App Sandbox (a sandboxed app cannot open AppleSMC).
# The string catalog becomes Contents/Resources/<language>.lproj, where SwiftUI and String(localized:) look.
# The icon is drawn at every build by icon.sh from icon.swift (about a second the first time, then a tenth): the bundle
# never uses a committed render, so the art cannot drift from its source.
make_bundle() {
  python3 - "$1" "$2" "$VERSION" "$BUILD" "$MIN_MACOS" "$UPDATE_FEED" "$UPDATE_PUBLIC_KEY" "$UPDATE_INTERVAL" "${LANGUAGES[@]}" <<'PY'
from pathlib import Path
import plistlib
import shutil
import sys

contents = Path(sys.argv[1]) / "Contents"
(contents / "MacOS").mkdir(parents=True, exist_ok=True)
shutil.copy2(sys.argv[2], contents / "MacOS" / "FanMonitor")
framework = contents / "Frameworks" / "Sparkle.framework"
if framework.exists():
    shutil.rmtree(framework)
# The two sandbox XPC services are optional for an unsandboxed host. Omit their top-level symlink too.
shutil.copytree(Path(sys.argv[2]).parent / framework.name, framework, symlinks=True,
                ignore=shutil.ignore_patterns("XPCServices"))
with (contents / "Info.plist").open("wb") as handle:
    plistlib.dump({
        "CFBundleDevelopmentRegion": sys.argv[9],
        "CFBundleExecutable": "FanMonitor",
        "CFBundleIconFile": "AppIcon",
        "CFBundleLocalizations": sys.argv[9:],
        "CFBundleIdentifier": "dev.neednerd.fanmonitor",
        "CFBundleName": "Fan Monitor",
        "CFBundlePackageType": "APPL",
        "CFBundleShortVersionString": sys.argv[3],
        "CFBundleVersion": sys.argv[4],
        "LSMinimumSystemVersion": sys.argv[5],
        "LSUIElement": True,
        "NSHighResolutionCapable": True,
        "SUFeedURL": sys.argv[6],
        "SUPublicEDKey": sys.argv[7],
        "SUEnableSystemProfiling": False,
        "SUScheduledCheckInterval": int(sys.argv[8]),
        "SUVerifyUpdateBeforeExtraction": True,
    }, handle)
PY
  rm -rf "$1/Contents/Resources/"*.lproj
  mkdir -p "$1/Contents/Resources"
  xcrun xcstringstool compile "$CATALOG" -o "$1/Contents/Resources" >/dev/null
  "$SCRIPTS_DIR/icon.sh" icns "$1/Contents/Resources/AppIcon.icns"
  local language
  for language in "${LANGUAGES[@]}"; do
    [[ -d "$1/Contents/Resources/$language.lproj" ]] || { echo "bundle.sh: no $language.lproj from $CATALOG" >&2; return 1; }
  done
}

# For release.sh: run.sh leaves Sparkle out. SIGN selects Developer ID or ad-hoc.
sign_sparkle() {
  local framework="$1/Contents/Frameworks/Sparkle.framework" nested
  for nested in "$framework/Autoupdate" "$framework/Updater.app" "$framework"; do
    codesign --force --options runtime "${SIGN[@]}" "$nested" || return 1
  done
}

verify_update_bundle() {
  local app="$1" plist="$1/Contents/Info.plist" framework="$1/Contents/Frameworks/Sparkle.framework"
  [[ "$(plutil -extract SUFeedURL raw -expect string "$plist")" == "$UPDATE_FEED" &&
     "$(plutil -extract SUPublicEDKey raw -expect string "$plist")" == "$UPDATE_PUBLIC_KEY" &&
     "$(plutil -extract SUEnableSystemProfiling raw -expect bool "$plist")" == false &&
     "$(plutil -extract SUScheduledCheckInterval raw -expect integer "$plist")" == "$UPDATE_INTERVAL" &&
     -f "$framework/Autoupdate" && -x "$framework/Updater.app/Contents/MacOS/Updater" &&
     ! -e "$framework/Versions/Current/XPCServices" ]] || return 1
  if plutil -extract SUEnableAutomaticChecks raw "$plist" >/dev/null 2>&1; then return 1; fi
  codesign --verify --deep --strict "$app"
}
