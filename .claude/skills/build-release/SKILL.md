---
name: build-release
description: Builds, notarizes and publishes a Fan Monitor release on GitHub, then checks it as users get it. It raises the version and the build, writes the release notes, runs release.sh, publishes with gh release create, and checks the Sparkle feed, the download and Gatekeeper, then updates the Homebrew cask in filnik/homebrew-tap. The maintainer only commits and pushes the version change. Use for "/build-release", "/build-release 0.2.0", "facciamo la release", "pubblica la nuova versione", "release 0.1.2". Not for a test build on this Mac (scripts/release.sh --adhoc) or for the README.
---

# build-release

The maintainer's release, start to end, with one stop: the maintainer commits and pushes the version change, nothing
else. The steps and their reasons are in `docs/RELEASE.md`; this skill runs them and checks each one.

```
preflight → version → notes → release.sh → stop: commit + push (maintainer) → gh release create → check what users get → Homebrew cask → report
```

## Rules

- **Commit and push are the maintainer's.** The skill stops once, at step 5, gives the command and waits.
- **Outside the sandbox.** Signing, notarizing, the Finder layout, Sparkle's signature and gh need the keychain,
  Apple Events and the network. Say once, before step 4, that macOS may ask to let `codesign` or `sign_update` use
  the keychain, and that Finder opens the disk image's window for a moment.
- **Never read, print or copy a private key.** `release.sh` uses them through the keychain.
- **Only team V82MZ523W9.** `release.sh` takes no other identity.
- **The maintainer's notary profile is `fan-monitor`,** not the script's default `fan-monitor-notary`. Give it
  through `NOTARY_PROFILE`. "No Keychain password item found for profile" means a wrong name, not a keychain out of
  reach: it works from a background session too.
- **gh acts as the repository's owner, filnik.** `gh auth status` names the active account. When it is another
  one, prefix every gh command with `GH_CONFIG_DIR=~/.config/gh-personal`.
- **Never `--draft` or `--prerelease`.** The Sparkle feed goes through `releases/latest`, which skips both.
- **Releases are immutable** (repository setting, on since 7 Dec 2026). Once published, a release's assets and its tag
  can't be edited, replaced, deleted or moved, and a tag name can't be reused, even after the release is deleted.
  Never `gh release upload --clobber`, `gh release delete-asset`, or a tag move after step 6. A bad release is fixed
  by a new version, never by patching it. The notes text can still be edited.
- **Never install or uninstall the cask on this Mac.** Its `uninstall` stops the real fan service; `brew audit`
  only downloads and checks.

## 1. Preflight

Stop and say why at the first failure:

- `git status --porcelain` is empty, the branch is `main`, and after `git fetch`, HEAD is `origin/main`;
- the last tag, `git describe --tags --abbrev=0`, is published (`gh release view <tag>`);
- `git log --oneline <last tag>..HEAD` lists the changes. If none changes the app, the service or the disk image,
  ask whether to release anyway;
- `./check.sh --all` passes;
- the tap checkout, `~/Documents/projects/homebrew-tap`, has a clean `git status --porcelain` and is up to date with
  its `origin/main`.
- Eject every Fan Monitor disk image still mounted: a volume named `Fan Monitor` or `Fan Monitor <n>`, or an
  `hdiutil info` image path ending in `Fan-Monitor-*.dmg`. `release.sh` stops at the end over one, after notarizing.
  Check first that no process runs from the volume (`ps -axo pid,command | grep "/Volumes/Fan Monitor"`), then
  `hdiutil detach "<mount point>"`. If a process does run from it, ask the maintainer.

## 2. Version

- `VERSION`: the argument; without one, raise the last number (0.1.1 → 0.1.2).
- `BUILD`: always the last one plus one. Sparkle compares builds, and the app compares the service's build with its
  own.
- Change only the `VERSION=` and `BUILD=` lines of `app/scripts/bundle.sh`.
- No tag `v<VERSION>` may exist, here or on GitHub.

## 3. Release notes

Write `app/dist/release/notes-<VERSION>.md`, in English (`dist/` is ignored), and add the same changes at the top
of `CHANGELOG.md` as `## <VERSION> (build <BUILD>), <d Mon YYYY>`, in the form of the entries below it (committed with
the version in step 5). Base it on the commits since the last
tag, in the app's own words: name things as the English UI does. Leave out what users don't see: tests, docs,
scripts, refactors. Use this form:

```markdown
**What's new**

- <one line per change users notice, most important first>

**Update:** Fan Monitor <previous version> finds this release with **Check for Updates…** in Settings › About, or by itself if automatic updates are on; it updates the fan service too.

**Install**

1. Download `Fan-Monitor-<VERSION>.dmg` below, open it and drag **Fan Monitor** to Applications.
2. Open Fan Monitor from Applications: it registers its fan service by itself.
3. Turn Fan Monitor on in **System Settings › General › Login Items & Extensions** (on macOS 14, **Login Items**); it takes an administrator.

Needs a Mac with Apple Silicon and macOS 14 or later. Signed with a Developer ID and notarized by Apple. <the README's status line, if it still says the app is early>. More in the [README](https://github.com/filnik/mac-fans#readme) and the [FAQ](https://github.com/filnik/mac-fans/blob/main/docs/FAQ.md).
```

The notes end with a **SHA-256** line, added in step 4 once the disk image exists (it can't be computed before).

In 0.1.0, **Check for Updates…** sits in Settings › Service. When the previous version is 0.1.0, the update line
names that place.

## 4. Build

Run `cd app && NOTARY_PROFILE=fan-monitor scripts/release.sh` outside the sandbox, with `run_in_background: true`: notarizing twice takes 5 to 15
minutes. Wait for the notification without polling.

- **It fails:** report the script's last lines. Its messages say what to fix: the identity, the notary profile,
  Finder automation, or another volume named Fan Monitor. Keep the version change for the retry.
- **It succeeds:** check, from `app/dist/release/`:
  - `appcast.xml`:
    - `sparkle:shortVersionString` is `VERSION` and `sparkle:version` is `BUILD`;
    - the URL is `https://github.com/filnik/mac-fans/releases/download/v<VERSION>/Fan-Monitor-<VERSION>.dmg`;
    - `length` is the disk image's size in bytes.
  - `spctl -a -t open --context context:primary-signature -v Fan-Monitor-<VERSION>.dmg` says `accepted` and
    `Notarized Developer ID`.
  - Compute the disk image's SHA-256 with `shasum -a 256 Fan-Monitor-<VERSION>.dmg` and end `notes-<VERSION>.md`
    with a blank line and this line, which step 7 checks:

    ```markdown
    **SHA-256** (`Fan-Monitor-<VERSION>.dmg`): `<64 hex digits>`
    ```

## 5. Stop: commit and push (maintainer)

Show the release notes. Then write this one command, with the attribution lines the session asks for, to
`<scratchpad>/approve.sh` with the Write tool, show it, and ask for `/approve` (CLAUDE.md, "Commits and pushes"):

```
cd <repo> && git add app/scripts/bundle.sh CHANGELOG.md && git commit -m "Version <VERSION>, build <BUILD>" -m "<attribution>" && git push
```

Wait for the maintainer. Then check:
- `git status --porcelain` is empty;
- HEAD is `origin/main`;
- `git diff --stat HEAD~1 HEAD` shows only `app/scripts/bundle.sh` and `CHANGELOG.md`.

If anything else changed since step 4, the disk image no longer matches HEAD: stop and say so.

## 6. Publish

From `app/dist/release/`, outside the sandbox:

```
gh release create v<VERSION> Fan-Monitor-<VERSION>.dmg appcast.xml --target <full HEAD sha> --title "Fan Monitor <VERSION>" --notes-file notes-<VERSION>.md
```

The tag goes on the commit the disk image was built from. With assets, gh creates a draft, uploads both files and
only then publishes (gh 2.102 documents it for immutable releases), so the published release holds them from the
start; the notes already carry the SHA-256. If the command fails midway, it deletes its own draft: run it again.
Nothing may touch the assets or the tag afterwards.

## 7. Check what users get

Outside the sandbox, in `$TMPDIR`, deleting the downloads afterwards:

- `curl -sSL https://updates.neednerd.dev/fan-monitor/appcast.xml` (the feed every copy of the app asks) is
  byte-for-byte the local `appcast.xml`;
- `curl -sSL` of the appcast's URL gives the disk image with the same SHA-256, and `spctl` accepts the download as
  `Notarized Developer ID`;
- the `SHA-256` line at the end of the published notes (`gh release view v<VERSION> --json body --jq .body`) equals
  `shasum -a 256` of that download;
- `https://github.com/filnik/mac-fans/releases/latest` redirects to `v<VERSION>`;
- `gh release view v<VERSION> --json isDraft,isPrerelease,isImmutable,assets` shows a release that is neither a
  draft nor a pre-release, is immutable, and has the disk image and `appcast.xml`.

## 8. Homebrew cask

In `~/Documents/projects/homebrew-tap/Casks/fan-monitor.rb` change only `version` to `VERSION` and `sha256` to the
disk image's SHA-256 checked in step 7. Then, outside the sandbox, check it through a temporary tap that is removed
afterwards, so the maintainer's Homebrew keeps no trace:

```
T="$(brew --repository)/Library/Taps/filnik/homebrew-tap"   # must not exist; if it does, stop and ask
mkdir -p "$T/Casks" && cp Casks/fan-monitor.rb "$T/Casks/"
export HOMEBREW_NO_REQUIRE_TAP_TRUST=1 HOMEBREW_NO_AUTO_UPDATE=1
brew style --cask filnik/tap/fan-monitor
brew audit --cask --strict --online filnik/tap/fan-monitor
brew livecheck --cask filnik/tap/fan-monitor                # VERSION ==> VERSION
rm -rf "$(brew --repository)/Library/Taps/filnik"; rm -f ~/Library/Caches/Homebrew/downloads/*--Fan-Monitor-<VERSION>.dmg
```

All three must pass. The tap's commit and push are the maintainer's, in the report.

## 9. Report

In the maintainer's language:
- the release link, the version and build, and the disk image's SHA-256 (the same as in the notes);
- the checks of step 7;
- how to update: **Check for Updates…** in the installed app's Settings (in 0.1.0, Settings › Service). From 0.1.2
  the updated app then updates the fan service by itself, whatever **Automatic updates** says. Coming from 0.1.1 or
  earlier with automatic updates off, the new app still does it: the choice is the new app's.

Write the tap's command, with the attribution lines, to `<scratchpad>/approve.sh` with the Write tool, show it, and
ask for `/approve`:

```
cd ~/Documents/projects/homebrew-tap && git commit -am "fan-monitor <VERSION>" -m "<attribution>" && git push
```

Offer to read the logs after the update:
- `/usr/bin/log show --last 1h --predicate 'subsystem == "dev.neednerd.fanmonitor" AND process == "FanMonitor"' --info`
- `tail /var/log/fancurve.log`
