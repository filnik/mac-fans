#!/bin/bash
# Builds the Fan Monitor release in dist/release: Fan Monitor.app with fancurve inside, and Fan-Monitor-<version>.dmg,
# signed with Developer ID, notarized and stapled. Apple Silicon only. The dmg gets that name only once Apple has
# accepted it: a file called Fan-Monitor-<version>.dmg is always the one to publish.
#   scripts/release.sh [--adhoc]
#   --adhoc         ad-hoc signatures and no notarization: to try the bundle and the dmg on this Mac (no updater, and
#                   macOS registers the fan service only from the notarized app). The dmg is
#                   Fan-Monitor-<version>-adhoc-UNSIGNED.dmg
#   SIGN_IDENTITY   which "Developer ID Application" identity of that team, if the keychain has more than one
#   NOTARY_PROFILE  the notarytool keychain profile (default fan-monitor-notary)
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ROOT_DIR="$(cd "$PROJECT_DIR/.." && pwd)"
source "$PROJECT_DIR/scripts/bundle.sh"
TEAM_ID=V82MZ523W9
NOTARY_PROFILE="${NOTARY_PROFILE:-fan-monitor-notary}"
LABEL=dev.neednerd.fancurve
OUT="$PROJECT_DIR/dist/release"
APP="$OUT/Fan Monitor.app"

fail() { echo "release.sh: $*" >&2; exit 1; }

ADHOC=0
case "${1:-}" in
  "") ;;
  --adhoc) ADHOC=1 ;;
  *) echo "usage: release.sh [--adhoc]" >&2; exit 2 ;;
esac
if [[ $ADHOC == 1 ]]; then FINAL_DMG="$OUT/Fan-Monitor-$VERSION-adhoc-UNSIGNED.dmg"; else FINAL_DMG="$OUT/Fan-Monitor-$VERSION.dmg"; fi

# --- Before building anything: the identity and the notary profile ---------------------------------------------------
if [[ $ADHOC == 1 ]]; then
  SIGN=(--sign -)
else
  # Only Developer ID Application identities of TEAM_ID count: the keychain may hold other teams' certificates.
  FOUND="$(security find-identity -v -p codesigning | grep -F '"Developer ID Application: ' | grep -F "($TEAM_ID)\"" || true)"
  if [[ -n "${SIGN_IDENTITY:-}" ]]; then FOUND="$(grep -F -- "$SIGN_IDENTITY" <<<"$FOUND" || true)"; fi
  case "$(grep -c . <<<"$FOUND" || true)" in
    0)
      cat >&2 <<EOF
release.sh: no "Developer ID Application" identity of team $TEAM_ID in the keychain${SIGN_IDENTITY:+ matching "$SIGN_IDENTITY"}.
Create the certificate once (only the team's Account Holder can), either way:
  - Xcode › Settings › Accounts › the team › Manage Certificates… › + › Developer ID Application
  - https://developer.apple.com/account/resources/certificates/add › Developer ID › Developer ID Application, with a
    certificate signing request from Keychain Access; then double-click the downloaded .cer
Check it with:  security find-identity -v -p codesigning
No certificate: scripts/release.sh --adhoc builds the same bundle and dmg, ad-hoc signed, for this Mac only.
EOF
      exit 1 ;;
    1) ;;
    *) echo "$FOUND" >&2; fail "more than one identity of team $TEAM_ID: set SIGN_IDENTITY to one of the hashes above" ;;
  esac
  # The hash, not the name: two certificates can share a name.
  SIGN=(--sign "$(awk '{print $2}' <<<"$FOUND")" --timestamp)
  if ! CHECK="$(xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" 2>&1)"; then
    tail -3 <<<"$CHECK" >&2
    cat >&2 <<EOF
release.sh: the notarytool keychain profile "$NOTARY_PROFILE" is missing or does not work (see above).
Store it once, with an app-specific password (https://account.apple.com › Sign-In and Security › App-Specific Passwords):
  xcrun notarytool store-credentials "$NOTARY_PROFILE" --apple-id YOUR-APPLE-ID --team-id $TEAM_ID
or with an App Store Connect API key (https://appstoreconnect.apple.com/access/integrations/api):
  xcrun notarytool store-credentials "$NOTARY_PROFILE" --key AuthKey_KEYID.p8 --key-id KEYID --issuer ISSUER-UUID
Another profile name: NOTARY_PROFILE=name scripts/release.sh
EOF
    exit 1
  fi
fi

signed_team() { codesign -dv "$1" 2>&1 | sed -n 's/^TeamIdentifier=//p'; }

# sign FILE [codesign options]: hardened runtime, and with Developer ID a secure timestamp and the expected team.
sign() {
  codesign --force --options runtime "${SIGN[@]}" "${@:2}" "$1"
  [[ $ADHOC == 1 || "$(signed_team "$1")" == "$TEAM_ID" ]] || fail "$1 is signed by team '$(signed_team "$1")', not $TEAM_ID"
}

# Check the finished signatures, including the absence of exceptions to hardened runtime.
verify_runtime() {
  local details requirement
  details="$(codesign -dvv -- "$1" 2>&1)" || return 1
  grep -Eq '^CodeDirectory .*flags=.*[(,]runtime[,)]' <<<"$details" || return 1
  requirement='!entitlement["com.apple.security.get-task-allow"] and !entitlement["com.apple.security.cs.disable-library-validation"] and !entitlement["com.apple.security.cs.allow-dyld-environment-variables"]'
  codesign --verify --strict "-R=$requirement" -- "$1" 2>/dev/null
}

# notarize FILE: uploads it and waits for Apple; anything but Accepted prints Apple's log and stops.
notarize() {
  local out id
  out="$(xcrun notarytool submit "$1" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1 | tee /dev/stderr)" \
    || fail "notarytool could not submit $(basename "$1")"
  if ! grep -q "status: Accepted" <<<"$out"; then
    id="$(sed -n 's/^ *id: //p' <<<"$out" | head -1)"
    [[ -z "$id" ]] || xcrun notarytool log "$id" --keychain-profile "$NOTARY_PROFILE" >&2 || true
    fail "Apple did not accept $(basename "$1")"
  fi
}

# The read-write image while Finder lays out its window; detached on the way out, even after a failure.
MOUNT=""
detach_image() {
  [[ -n "$MOUNT" ]] || return 0
  hdiutil detach -quiet "$MOUNT" || { sleep 2; hdiutil detach -quiet -force "$MOUNT"; } || return 1
  MOUNT=""
}

# lay_out_window VOLUME: Finder writes the window into the volume's .DS_Store: icon view without toolbar or sidebar,
# 660×420 with its title bar, 128-point icons at the centres icon.swift draws the background around (DMGLayout), and
# the 660×392 background.
# Finder knows a disk by its name, so no other volume of that name may be mounted.
lay_out_window() {
  osascript - "$1" <<'APPLESCRIPT'
on run {volumeName}
  with timeout of 60 seconds
    tell application "Finder"
      tell disk volumeName
        open
        set current view of container window to icon view
        set toolbar visible of container window to false
        set statusbar visible of container window to false
        set bounds of container window to {200, 120, 860, 540}
        set opts to icon view options of container window
        set arrangement of opts to not arranged
        set icon size of opts to 128
        set text size of opts to 13
        set background picture of opts to file ".background:background.tiff"
        set position of item "Fan Monitor.app" to {170, 148}
        set position of item "Applications" to {490, 148}
        close
        open
        update without registering applications
        delay 1
        close
      end tell
    end tell
  end timeout
end run
APPLESCRIPT
}

# --- Build: the app, and fancurve as install.sh builds it ------------------------------------------------------------
WORK="$(mktemp -d)"
trap 'detach_image || true; rm -rf "$WORK"' EXIT
# An ad-hoc signature has no team, so the hardened runtime refuses Sparkle.framework: only a weak link lets it start.
LINK=()
[[ $ADHOC == 0 ]] || LINK=(-Xlinker -weak_framework -Xlinker Sparkle)
swift build -c release --arch arm64 --package-path "$PROJECT_DIR" "${SWIFT_SDK[@]}" ${LINK[@]+"${LINK[@]}"}
BINARY_DIR="$(swift build -c release --arch arm64 --package-path "$PROJECT_DIR" --show-bin-path)"
SPARKLE_TOOLS="$PROJECT_DIR/.build/artifacts/sparkle/Sparkle/bin"
if [[ $ADHOC == 0 ]]; then
  [[ "$("$SPARKLE_TOOLS/generate_keys" -p)" == "$UPDATE_PUBLIC_KEY" ]] || fail "Sparkle keychain key does not match SUPublicEDKey"
fi
cc -DTEST -o "$WORK/fancurve-test" "$ROOT_DIR/fancurve.c"
"$WORK/fancurve-test"
# install.sh's flags, plus what a binary that runs on other Macs needs: the architecture and the oldest macOS.
cc -O2 -Wall -framework IOKit -arch arm64 -mmacosx-version-min="$MIN_MACOS" -DFANCURVE_BUNDLED \
  -DFANCURVE_VERSION="\"$VERSION\"" -DFANCURVE_BUILD="$BUILD" -o "$WORK/fancurve" "$ROOT_DIR/fancurve.c"

# --- The bundle: SMAppService looks for the plist in Contents/Library/LaunchDaemons ----------------------------------
rm -rf "$APP"
mkdir -p "$OUT"
make_bundle "$APP" "$BINARY_DIR/FanMonitor"
if [[ $ADHOC == 1 ]]; then
  otool -l "$APP/Contents/MacOS/FanMonitor" | grep -A2 LC_LOAD_WEAK_DYLIB | grep Sparkle >/dev/null ||
    fail "Sparkle is not linked weakly: this build would not start"
fi
install -m 755 "$WORK/fancurve" "$APP/Contents/MacOS/fancurve"
mkdir -p "$APP/Contents/Library/LaunchDaemons"
install -m 644 "$PROJECT_DIR/LaunchDaemons/$LABEL.plist" "$APP/Contents/Library/LaunchDaemons/$LABEL.plist"
plutil -lint "$APP/Contents/Info.plist" "$APP/Contents/Library/LaunchDaemons/$LABEL.plist" >/dev/null

verify_sdk "$APP/Contents/MacOS/FanMonitor" || fail "the app was not linked against the macOS $SDK_VERSION SDK"

# --- Sign nested executables and bundles before the outer app --------------------------------------------------------
sign_sparkle "$APP"
sign "$APP/Contents/MacOS/fancurve" --identifier "$LABEL"
sign "$APP"
verify_update_bundle "$APP" || fail "invalid update configuration or bundle signature"
FRAMEWORK="$APP/Contents/Frameworks/Sparkle.framework"
for nested in "$FRAMEWORK/Autoupdate" "$FRAMEWORK/Updater.app" "$FRAMEWORK"; do
  verify_runtime "$nested" || fail "invalid hardened runtime signature on $nested"
  [[ $ADHOC == 1 || "$(signed_team "$nested")" == "$TEAM_ID" ]] || fail "unexpected team on $nested"
done
verify_runtime "$APP" && verify_runtime "$APP/Contents/MacOS/fancurve" || fail "invalid hardened runtime signature"
plist="$APP/Contents/Library/LaunchDaemons/$LABEL.plist"
[[ "$(plutil -extract SpawnConstraint.team-identifier raw -expect string "$plist")" == "$TEAM_ID" &&
   "$(plutil -extract SpawnConstraint.signing-identifier raw -expect string "$plist")" == "$LABEL" &&
   "$(plutil -extract SpawnConstraint.validation-category raw -expect integer "$plist")" == 6 ]] || fail "invalid daemon spawn constraint"

if [[ $ADHOC == 0 ]]; then
  # The app's own ticket: the dmg's does not follow the app once it is copied out.
  ditto -c -k --keepParent "$APP" "$WORK/Fan Monitor.zip"
  notarize "$WORK/Fan Monitor.zip"
  xcrun stapler staple "$APP"
fi

# --- The dmg: the app next to a link to /Applications. Built in $WORK: it reaches dist/release only when all is done --
# A read-write image first, so Finder can store the window's look in it; then compressed to UDZO.
DMG="$WORK/$(basename "$FINAL_DMG")"
mkdir -p "$WORK/dmg/.background"
ditto "$APP" "$WORK/dmg/Fan Monitor.app"
ln -s /Applications "$WORK/dmg/Applications"
"$PROJECT_DIR/scripts/icon.sh" background "$WORK/dmg/.background/background.tiff"
# -srcfolder alone sizes the image to its files: leave room for the .DS_Store Finder writes.
hdiutil create -quiet -volname "Fan Monitor" -srcfolder "$WORK/dmg" -fs HFS+ -format UDRW \
  -size "$(( $(du -sm "$WORK/dmg" | cut -f1) + 20 ))m" -ov "$WORK/rw.dmg"
MOUNT="$(hdiutil attach -readwrite -noverify -noautoopen "$WORK/rw.dmg" | sed -n 's|^/dev/[^[:space:]]*[[:space:]]*Apple_HFS[[:space:]]*||p')"
[[ -d "$MOUNT" ]] || fail "could not mount the read-write image"
# A release never ships a plain window; an ad-hoc build may, with a warning.
PROBLEM=""
if [[ "$MOUNT" != "/Volumes/Fan Monitor" ]]; then
  PROBLEM="another volume named Fan Monitor is mounted, and Finder tells disks apart by name: eject it, then run release.sh again"
elif ! FINDER="$(lay_out_window "Fan Monitor" 2>&1)"; then
  PROBLEM="Finder could not lay out the dmg window: $FINDER
If macOS refused the request (-1743, not authorized), allow the terminal that runs release.sh to control Finder:
System Settings › Privacy & Security › Automation › iTerm (or that terminal) › Finder. Then run release.sh again"
else
  for _ in {1..20}; do [[ -f "$MOUNT/.DS_Store" ]] && break; sleep 0.5; done
  [[ -f "$MOUNT/.DS_Store" ]] || PROBLEM="Finder wrote no .DS_Store into the image, so its window would open plain"
fi
if [[ -n "$PROBLEM" ]]; then
  [[ $ADHOC == 1 ]] || fail "$PROBLEM"
  echo "release.sh: warning: $PROBLEM. The ad-hoc dmg opens as a plain window." >&2
fi
sync
detach_image || fail "could not eject the image at $MOUNT: converting it attached could ship a damaged dmg"
hdiutil convert -quiet "$WORK/rw.dmg" -format UDZO -imagekey zlib-level=9 -o "$DMG"
rm -f "$WORK/rw.dmg"
codesign "${SIGN[@]}" "$DMG"
if [[ $ADHOC == 0 ]]; then
  [[ "$(signed_team "$DMG")" == "$TEAM_ID" ]] || fail "$DMG is signed by team '$(signed_team "$DMG")', not $TEAM_ID"
  notarize "$DMG"
  xcrun stapler staple "$DMG"
  xcrun stapler validate "$DMG"
  # What Gatekeeper will say on another Mac.
  spctl --assess --type execute -vv "$APP"
  spctl --assess --type open --context context:primary-signature -vv "$DMG"
fi
hdiutil verify -quiet "$DMG"
if [[ $ADHOC == 0 ]]; then
  python3 "$PROJECT_DIR/scripts/appcast.py" "$APP/Contents/Info.plist" "$DMG" "$WORK/appcast.xml" "$SPARKLE_TOOLS/sign_update"
fi
# The dmg and its appcast go out together. Interrupted, the dmg may lack an appcast: it never sits next to an older one.
publish() {
  [[ $ADHOC == 1 ]] || rm -f "$OUT/appcast.xml"
  mv "$DMG" "$FINAL_DMG"
  [[ $ADHOC == 1 ]] || mv "$WORK/appcast.xml" "$OUT/appcast.xml"
}
publish
DMG="$FINAL_DMG"

echo "Built $APP"
echo "Built $DMG ($(shasum -a 256 "$DMG" | cut -c1-64))"
if [[ $ADHOC == 1 ]]; then
  echo "Ad-hoc signed and not notarized: for this Mac only, and macOS registers the fan service only from a notarized app."
else
  printf 'gh release create %q %q %q --title %q --notes %q\n' \
    "v$VERSION" "$DMG" "$OUT/appcast.xml" "Fan Monitor $VERSION" "Fan Monitor $VERSION for Apple Silicon, macOS $MIN_MACOS or later."
fi
