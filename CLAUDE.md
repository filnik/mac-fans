# mac-fans: notes for agents

Fan control for Apple Silicon Macs:
- `fancurve`, a root daemon in C;
- `fans`, a CLI;
- Fan Monitor, a SwiftUI menu bar app in `app/`.

Read `README.md` and the user guide in `docs/guide/` for what it does, and `PROTOCOL.md` before touching anything that crosses the daemon–app boundary.

## How a session works

The main session directs; agents do the work (the maintainer, 7 Dec 2026: keep the main session clean).
- **Main session:** talks with the maintainer, decides, writes each agent's brief, checks what comes back (the diff
  stat, the few lines that prove it, the tests rerun), keeps the design canvas and memory current through their
  agents, and proposes the commits through `/approve`. It doesn't read whole files, logs or long outputs itself.
- **Agents:** implementation, reviews, log and data analysis, research, renders, the canvas. Independent parts run in
  parallel, never two agents on the same files; model and effort follow the session's quota line (root or
  safety-critical code is the hard class).
- **Codex when possible:** the maintainer (19 Dec 2026) prefers agents on Codex. Delegate with `/sub-codex` and
  `--force-folder`; this line authorizes the flag in this repo. Work that sub-codex keeps for Claude (subtle
  diagnoses, the design of root or safety-critical code) goes to Codex only when he asks, on Astra (`--important`).
  A Claude review then checks it before it counts as done.

## Architecture

| Path | What it is |
|------|------------|
| `fancurve.c` | the daemon, one file; ordered as below |
| `smc.h` | SMC access over IOKit and the fan helpers. Shared by `fancurve`, `fans` and the app (`app/Sources/CSMC`) |
| `fans.c` | CLI: shows the fans and keys; `sudo ./fans auto\|max\|<rpm>` |
| `PROTOCOL.md` | **the contract** between daemon and app: socket commands, status JSON (v2), ring formats, settings |
| `sim/` | runs the real `fancurve.c` against a fake SMC, clock, power source and `pmset` |
| `install.sh`, `uninstall.sh`, `dev.neednerd.fancurve.plist`, `*.newsyslog.conf` | install from source |
| `app/Sources/CSMC` | read-only C wrappers around `smc.h` |
| `app/Sources/FanMonitor` | the app |
| `app/LaunchDaemons/` | the daemon's plist inside the released bundle (`SMAppService.daemon`) |
| `app/scripts/` | `run.sh` (local build to `app/dist`), `release.sh` (signed and notarized dmg, `--adhoc` for tests), `bundle.sh` (the version, in one place, and the bundle), `icon.sh` + `icon.swift` (the app icon and the dmg window's background, drawn at every build; new art replaces `drawIcon` and `drawBackground`), `preview.sh` + `preview.swift` (render views to PNG without launching the app), `readme-images.sh` (draws every image of `README.md` and `docs/` into `docs/img`), `integration.sh` |
| `README.md` | for users: what it does, install, first launch, privacy, the commonest FAQ. Short: depth goes to `docs/` |
| `docs/README.md` | the documentation index: user guide and developer docs |
| `docs/guide/` | the user guide: `menu-bar-and-panel.md`, `fans.md` (profiles, curve, By hand), `settings.md` (the four tabs, every control and its default), `behaviours.md` (calls, keep awake, energy mode, charger, power history, runaway processes, notifications, updates, donations, reports), `service.md` (approval, Update, Repair, Remove, when it stops), `compatibility.md` |
| `docs/FAQ.md` | every entry titled by the symptom, with a **Solution:** and the exact Settings path |
| `docs/BUILDING.md`, `docs/CLI.md`, `docs/LOGS.md`, `docs/RELEASE.md`, `CONTRIBUTING.md` | build and install from source, the `fans` CLI, the logs, releasing, tests and checks |
| `docs/img/` | the documentation's images, committed; only `readme-images.sh` writes them |

How `fancurve.c` is laid out:
1. pure control logic, with its `-DTEST` unit tests near the top: curve, hysteresis, hold, `take_step`, readings;
2. SMC and sensor reading;
3. sleep, wake and DarkWake;
4. the socket;
5. the history rings;
6. the main loop.

The daemon:
- talks to the app through `/var/run/fancurve.sock`; writes require root or an authorized app;
- publishes `/var/run/fancurve.json`;
- keeps history in `/var/db/fancurve/*.ring`;
- keeps settings in `/Library/Application Support/fancurve/settings`;
- logs to `/var/log/fancurve.log` (a new file at 50 MB, one `.old`), with stderr in `/var/log/fancurve.err` (1 MB at
  start, one `.old`). A file that cannot be renamed is emptied. A source install also has the `newsyslog` rule.

The app:
- reads the SMC directly through one shared `SMCReader` actor, read-only;
- reads the rings;
- sends commands over the socket;
- installs or removes the daemon with `SMAppService`, and installs it by itself at launch when `FirstLaunchInstall`
  finds nothing against it (never after a Remove);
- quits at launch when another copy with its bundle id started first (`SingleInstance`): the installed app wins over
  a `run.sh` build started later.

## Rules

- **Fan safety: "better louder when in doubt".** When unsure, run the fans louder.
  - Never leave a fan unmanaged: in manual with nobody driving it, or in mode 0 while `Ftst` is 1 (M3/M4 laptops).
    One exception no software can close: `Ftst` stuck at 1 and a fan that also refuses its maximum. The daemon
    refuses idle sleep, retries every cycle and logs it. A forced sleep or a stop gets 10 s of retries, then goes
    through. See `PROTOCOL.md`, "Fans on other Macs", the `Ftst` rules.
  - On stop, sleep or any failure, the fans go back to Apple, or to max if Apple can't take them.
  - Max cooling and sensor failure override everything: profiles, manual, call mode.
  - Every new path that writes the SMC gets a sim check.
- **Chip differences live in `smc.h`:**
  - the mode key is `F0md` (M5) or `F0Md` (M1–M4);
  - `Ftst` unlock exists only on M3/M4 laptops;
  - `FNum` may be missing (fanless Airs);
  - sensors go through `is_chip_sensor()`, and a sensor at 10 °C or less counts as off.
  Apple Silicon only: the build refuses Intel.
- **`PROTOCOL.md` changes with the code:**
  - any new socket command, status field, ring field or setting is documented there in the same change;
  - status stays backward compatible, with new fields optional.
- **Language:**
  - code comments, log lines, docs and commit-facing text are **English**;
  - the UI is localized in English (the source and fallback), Italian, French and German, and the language can be changed in Settings;
  - every new user-facing string goes into the string catalog with all four translations in the same change;
  - the daemon's status and errors stay English codes that the app translates;
  - "Report a Problem" text stays English, because it goes to GitHub issues;
  - the UI never says "Emergency" in any language: it says "Max cooling" ("Raffreddamento massimo", "Refroidissement maximal", "Maximale Kühlung").
- **The app is not sandboxed,** because a sandbox can't open AppleSMC. **No Mac App Store:** sandbox, root daemon and external donation links are all against its rules. Distribution is the Developer ID dmg only.
- **Release signing:**
  - only team **V82MZ523W9**; never another team in the keychain;
  - the notary keychain profile is `fan-monitor` on the maintainer's Mac, through `NOTARY_PROFILE` (`/build-release`
    does it); `fan-monitor-notary` is only `release.sh`'s default;
  - `release.sh` refuses other identities;
  - the first real signing opens a keychain prompt, so the owner runs it.
  - the Sparkle feed URL `https://updates.neednerd.dev/fan-monitor/appcast.xml` is permanent. Keep the EdDSA
    signing key in the login keychain only. Build every release with `app/scripts/release.sh`.
- **CPU:**
  - the app once burned 100% CPU redrawing the status item on a timer: redraw only on change, and measure any new polling (`ps`/`top`);
  - the daemon costs ~0.3% of a core; keep it there.
- **Privacy:**
  - the rings hold process names: they never leave the Mac;
  - "Report a Problem" shows the full report before anything is sent, and scrubs paths, host and identifiers;
  - no telemetry.

## Security

- Read access is public. Root at connect time can write. The bundled daemon trusts the hardened Developer ID
  app from team V82MZ523W9. Source installs default to root only and may pin one app with `--trust-app`.
- Never execute or open a client-supplied path. Keep privileged paths fixed. The app only uses sockets it
  opened and never reads inherited stdin. Keep get-task-allow, disable-library-validation and
  allow-dyld-environment-variables out of release signatures.
- Give every new socket command inputs in `fuzz/corpus/line`, a case in the harness's `canonical()` and socket
  state coverage in `fuzz/corpus/sock`. Simulate the authorized and denied paths.
- `./check.sh` must pass. It runs in the Git pre-commit hook and scans staged bytes for credentials and private
  machine data. Keep local patterns in `.git/info/leak-patterns`; only annotate reviewed false positives.

## Goal: nothing grows without a bound

Everything the daemon and the app write or keep has a cap or a fixed size: logs, ring files, state files, caches,
histories in memory, queues, tables, crash records. A rotation that fails must still hold the cap, for example by
truncating the file. When you add something that grows, add its cap and a test that crosses it, and write the cap
where the file or the structure is documented.

## Expert checks: security and leaks

Run them in every code review, whoever does it, and for every change that may affect either area:
- **Security:**
  - the socket, its commands and who may send them;
  - signing, entitlements and the daemon plist;
  - `install.sh` and `uninstall.sh`;
  - releases, Sparkle updates, the appcast and the keys;
  - privileged paths and anything that runs as root;
  - reports and logs that leave the Mac;
  - secrets.
- **Memory and resource leaks:**
  - C allocations, file descriptors, sockets and child processes such as `pmset`;
  - IOKit and CF objects, and Core Audio listeners;
  - timers, Tasks and closures that capture `self`;
  - caches and buffers keyed by time, pid or client.

How to run them:
- **Claude Code:** `/security-expert`, using playbook 71 for macOS privileged apps, and `/memory-leak-expert`, using the
  static-audit playbook (`ML-01`…).
- **Codex and other agents, which don't have the skills:** read the playbooks directly, when they exist on the
  machine:
  - `~/Documents/projects/sw_experts/experts/security/testing-monitoring-response/71-macos-privileged-app-verification.md`;
  - `~/Documents/projects/sw_experts/experts/memory-leaks/playbook/15-static-audit.md`.
- Run the checks that apply to the diff. Report each one as pass, fail or not applicable, with file:line. Before
  calling the work done, fix every fail or report it.
- To confirm a leak dynamically, use `./check.sh --all`, which includes a short native soak. Before a release, run
  `./check.sh --soak`.

## Don't, on the owner's Mac

- No `sudo`, no SMC writes, no `pmset` or `launchctl` writes.
- No killing processes, no CPU stress tests without asking.
- The installed daemon runs his fans: don't touch it or the running app.
- Commits and pushes are the owner's, through `/approve`:
  - write the exact command to this session's `<scratchpad>/approve.sh` with the Write tool. A Bash heredoc that holds the commit trips the commit guard. Name the files in `git add`, end the message with the attribution lines, then push.
  - show the command in the reply and ask for `/approve`. It runs only when he types it, and a proposal older than 30 minutes expires.
  - if `/approve` says it can't push, give the same command as `! …`.
  - one proposal at a time: a new `approve.sh` replaces the last.
- Commit email: `1144077+filnik@users.noreply.github.com`.

## Tests

```sh
cc -DTEST -Wall -Wextra -o /tmp/fancurve-test fancurve.c && /tmp/fancurve-test   # daemon logic
bash sim/run.sh                                  # fake hardware, real signature checks in sim/peer.c
bash fuzz/run.sh replay                          # protocol and file corpus under ASan/UBSan
./check.sh --all                                 # hook checks, working tree, history and short native leak soak
./check.sh --soak                                # release soak, several minutes on simulated hardware
cd app && swift build && swift test              # the app (Swift Testing)
app/scripts/preview.sh /tmp/renders              # every preset in preview.swift, light and dark, to PNG
app/scripts/release.sh --adhoc                   # the bundle and dmg without signing
```

- The resource soak runs the daemon and CLI on fake hardware and a headless Swift harness on a private socket.
  It checks native `leaks --atExit` output and post-warm-up RSS, footprint, descriptor, thread and child counts.
  Apple Clang ASan on arm64 macOS rejects `detect_leaks=1`. The usual fuzz checks still cover address and undefined behavior.
- All of them must pass before a change is done.
- A sim scenario that tested old behaviour gets updated with the reason, never deleted.
- Swift builds need the sandbox disabled.

## Design: keep it current

The Claude Design canvas **https://claude.ai/artifact/QnimyNPJvqD1SqAMrP2jaQ** must always match the app.
- **Every visual change** is drawn there in the same piece of work, from the real code and its `preview.sh` renders. That includes a new screen, sheet, card, setting, state, wording or size.
- When drawing reveals a mismatch in the app, fix the app or report it. Don't redraw around it.
- **Pages, not one long board.** The canvas is split into one page per area of the app:
  1. **Overview:** the menu bar item, the Overview tab in every state, the profile menu, By hand.
  2. **Energy:** Keep awake, the heat rule and energy mode in every state.
  3. **Battery:** the Power card, the charger warning and Power history in every state.
  4. **History**
  5. **Processes:** the list, details, Over time, Quit.
  6. **Settings:** every section and its states, e.g. Fans, Fan service, calls, Runaway processes, Help.
  7. **Dialogs:** Quit, donation, Report a Problem.
  8. **Notifications:** notifications and menu bar badges.
  9. **App icon & DMG:** the app icon and the disk image's window.
  10. **Notes:** technical notes, timings, rules.
  A new board goes on the page of its area, next to the boards it relates to. A new area gets its own page, in this list's order.
- Then tell the owner the canvas is updated.
- **Panel:** 420×640.
- **Styles:** theme `t`, `.font(.ui(...))`; dialogs drawn like the Quit confirmation sheet.
- **New views:** add a preset in `app/scripts/preview.swift` and look at the light and dark PNGs before calling the work finished.

## Docs: keep them true

- A change to what the user sees or what the app does (a control, a default, a state, a wording, a path, a timing) updates `README.md`, `docs/guide/` and `docs/FAQ.md` in the same piece of work, naming things as the English UI does. A README FAQ entry says the same as its `docs/FAQ.md` twin.
- A UI change that alters what a README or docs screenshot shows reruns `app/scripts/readme-images.sh` and commits `docs/img` with it.
- Build, CLI, logs and release facts live in `docs/BUILDING.md`, `docs/CLI.md`, `docs/LOGS.md` and `docs/RELEASE.md`; tests and checks in `CONTRIBUTING.md`.
