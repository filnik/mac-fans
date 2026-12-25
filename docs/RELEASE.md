# Releasing Fan Monitor

For the maintainer. `app/scripts/release.sh` builds `app/dist/release/Fan Monitor.app` with `fancurve` inside and
`Fan-Monitor-<version>.dmg`, for Apple Silicon and macOS 14 or later. Back to the [documentation](README.md).

## Once per Mac

1. A **Developer ID Application** certificate of the team, which only the Account Holder can create: Xcode › Settings ›
   Accounts › Manage Certificates… › + › Developer ID Application. `security find-identity -v -p codesigning` then
   lists `Developer ID Application: <name> (V82MZ523W9)`.
2. The notary credentials in the keychain, with an app-specific password from account.apple.com (or an App Store
   Connect API key: `--key AuthKey_<id>.p8 --key-id <id> --issuer <uuid>`):

   ```sh
   xcrun notarytool store-credentials fan-monitor-notary --apple-id <Apple ID> --team-id V82MZ523W9
   ```

3. The Sparkle EdDSA signing key, in the login keychain only. Its public half is `UPDATE_PUBLIC_KEY` in
   `app/scripts/bundle.sh`.

## For each release

1. Set `VERSION` and raise `BUILD` in `app/scripts/bundle.sh`, the one place they live, and add the release's
   changes at the top of [`CHANGELOG.md`](../CHANGELOG.md).
2. `cd app && swift test && scripts/release.sh`
3. Try the disk image on another Mac or another user: drag to Applications, Install…, approve, Remove.
4. Compute the disk image's SHA-256 (`shasum -a 256 app/dist/release/Fan-Monitor-<version>.dmg`) and end the release
   notes with this line, in this form:

   ```markdown
   **SHA-256** (`Fan-Monitor-<version>.dmg`): `<digest>`
   ```

5. Publish the disk image and `appcast.xml` together with `gh release create v<version> <dmg> <appcast> --target
   <sha> --title ... --notes-file ...`, the command the script prints plus `--target` and the notes.
   Afterwards check that the digest in the published notes equals `shasum -a 256` of the downloaded disk image.
6. If the release changes what a screenshot shows, run `app/scripts/readme-images.sh` first and commit `docs/img`.
7. Update the Homebrew cask, `Casks/fan-monitor.rb` in [filnik/homebrew-tap](https://github.com/filnik/homebrew-tap):
   `version` and `sha256` of the published disk image, then `brew style` and `brew audit --cask --strict --online`.
   The app updates itself through Sparkle (`auto_updates true`), so the cask matters for new installs only.

Releases are immutable (repository setting, on since 7 Dec 2026). Once published, a release's disk image, appcast
and tag can't be changed, replaced, deleted or moved, and the tag name can't be used again. With assets,
`gh release create` makes a draft, uploads them and then publishes, so the release is complete when it appears. A
bad release is fixed by a new version, never by editing it; only the notes text can still be edited.

Versions: `0.x` while the app is young, the second number for new behaviour and the third for fixes. The version
(`VERSION`, `CFBundleShortVersionString`) names the tag and the disk image and is what people read. The build
(`BUILD`, `CFBundleVersion`) is what Sparkle compares to decide an update is newer, and what the app compares with
the fan service's build: it only goes up, by one at every release, and no script checks that it did.

The release is tagged `v<version>` and its disk image is `Fan-Monitor-<version>.dmg`: the appcast points to
`https://github.com/filnik/mac-fans/releases/download/v<version>/Fan-Monitor-<version>.dmg`.

## What the script does, in order

1. Checks the signing identity and the notary profile, and stops with instructions if one is missing. It only takes a
   Developer ID Application identity of team `V82MZ523W9`;
   `SIGN_IDENTITY` picks one when there are several, `NOTARY_PROFILE` names another profile.
2. Builds the app (release, arm64), runs `fancurve`'s unit tests and compiles it with `install.sh`'s flags plus
   `-arch arm64 -mmacosx-version-min=14.0`.
3. Puts `fancurve` in `Contents/MacOS` and `app/LaunchDaemons/dev.neednerd.fancurve.plist` in
   `Contents/Library/LaunchDaemons`, where `SMAppService` looks for it. Before signing, it stops if the app does not
   declare macOS 14.0 as its oldest and the build's SDK as its SDK (`verify_sdk` in `app/scripts/bundle.sh`): macOS
   picks AppKit's and SwiftUI's behaviour by that SDK.
4. Signs Sparkle’s Autoupdate and Updater.app, the framework, `fancurve` and the outer app with the hardened
   runtime and a secure timestamp. Checks the nested signatures and the daemon’s spawn constraint.
5. Sends the app to Apple's notary service (`notarytool submit --wait`) and staples the ticket to it.
6. Builds the disk image with `hdiutil` (the app, a link to /Applications and the window's background) in a
   temporary folder, has Finder lay out its window, compresses it, signs it, notarizes it and staples it, then asks
   `spctl` what Gatekeeper will say.
7. Signs the stapled DMG with the Sparkle EdDSA key in the login keychain. Parses the generated appcast, checks
   its version, build, minimum macOS, download URL and byte length, and verifies its signature against the DMG.
   Both files are then ready in `app/dist/release/`.

## Updates through Sparkle

The feed URL, `https://updates.neednerd.dev/fan-monitor/appcast.xml`, is permanent: every copy of the app ever shipped
asks it. It redirects to GitHub Releases. The app asks every 6 hours (`SUScheduledCheckInterval` 21600 in
`app/scripts/bundle.sh`; Sparkle's default is a day and its minimum an hour), so a release reaches most users the same
day: four small requests a day per Mac. The feed and downloads use HTTPS. System profiling is off. Apple notarizes the
Developer ID release, and Sparkle verifies the final disk image’s EdDSA signature before extraction. Local and ad-hoc
builds keep the updater disabled. What users see is in the [guide](guide/behaviours.md#updates).

## The disk image window

The disk image opens as a styled window: a background picture with an arrow, the app on the left and Applications
on the right, 128-point icons, no toolbar or sidebar. The script builds a read-write image with the app, the
`Applications` link and `.background/background.tiff` (@1x and @2x through `tiffutil -cathidpicheck`), has Finder
write the window into its `.DS_Store` with `osascript`, then converts it to UDZO. Finder must be allowed:
System Settings › Privacy & Security › Automation › your terminal (iTerm) › Finder. The script stops when Finder
refuses or another volume named Fan Monitor is mounted (Finder tells disks apart by name); `--adhoc` only warns
and builds a plain window.

The app icon and the window's background are drawn by `app/scripts/icon.swift`, through `app/scripts/icon.sh`, at
every build (the icon; a release also draws the background): offline, the same pixels each time, about a second the
first time and a fifth after that. The bundle never uses a committed render; the only rendered copies in the
repository are the documentation's, in `docs/img`, drawn by `app/scripts/readme-images.sh`. New art goes in
`drawIcon` (the 1024 master on the macOS 26 grid) and `drawBackground` (the 660 × 392 picture, icons at
`DMGLayout`'s points, which `release.sh` uses too).

## A test build without Apple

`scripts/release.sh --adhoc` does the same with ad-hoc signatures and without Apple, to try the bundle and the disk
image on the Mac that built them; its image is `Fan-Monitor-<version>-adhoc-UNSIGNED.dmg`, never the release name.
This build has no updater: `Sparkle.framework` is in its bundle, but an ad-hoc signed app under the hardened runtime
cannot load it, so the app links it weakly and starts without it. Gatekeeper rejects the app and the image anywhere
else, and macOS registers a launch daemon only from a notarized app (`SMAppService.h`), so **Install…** needs the real
build.

## Not on the Mac App Store

An App Store app must be sandboxed and may not ask for root (App Review Guideline 2.4.5), and the sandbox refuses
AppleSMC, so even a read-only edition would have no sensors and no fans to show. Distribution is the Developer ID
disk image only.
