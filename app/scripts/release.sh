#!/bin/bash
# Builds the Fan Monitor release in dist/release: Fan Monitor.app with fancurve inside, and Fan-Monitor-<version>.dmg,
# signed with Developer ID, notarized and stapled. Apple Silicon only. The dmg gets that name only once Apple has
# accepted it: a file called Fan-Monitor-<version>.dmg is always the one to publish.
#   scripts/release.sh [--adhoc]
#   --adhoc         ad-hoc signatures and no notarization: to try the bundle and the dmg on this Mac (macOS registers
#                   the fan service only from the notarized app). The dmg is Fan-Monitor-<version>-adhoc-UNSIGNED.dmg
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

# --- Build: the app, and fancurve as install.sh builds it ------------------------------------------------------------
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
swift build -c release --arch arm64 --package-path "$PROJECT_DIR"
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
install -m 755 "$WORK/fancurve" "$APP/Contents/MacOS/fancurve"
mkdir -p "$APP/Contents/Library/LaunchDaemons"
install -m 644 "$PROJECT_DIR/LaunchDaemons/$LABEL.plist" "$APP/Contents/Library/LaunchDaemons/$LABEL.plist"
plutil -lint "$APP/Contents/Info.plist" "$APP/Contents/Library/LaunchDaemons/$LABEL.plist" >/dev/null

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
DMG="$WORK/$(basename "$FINAL_DMG")"
mkdir "$WORK/dmg"
ditto "$APP" "$WORK/dmg/Fan Monitor.app"
ln -s /Applications "$WORK/dmg/Applications"
hdiutil create -quiet -volname "Fan Monitor" -srcfolder "$WORK/dmg" -fs HFS+ -format UDZO -ov "$DMG"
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
