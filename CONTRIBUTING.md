# Contributing

How the repository is laid out, how to test a change and what it must pass before a commit. To build and install
from source, see [Building](docs/BUILDING.md). All documentation: [docs](docs/README.md).

- `fancurve` and `fans` are plain C with no dependencies; Fan Monitor is Swift and SwiftUI, with Sparkle for updates.
- Code comments, log lines and docs are in English. The app's text is in the string catalog, in English, Italian,
  French and German: a new string comes with all four.
- A change to the socket, the status file, the history files or the settings is documented in
  [`PROTOCOL.md`](PROTOCOL.md) in the same change.
- The [design canvas](https://claude.ai/artifact/QnimyNPJvqD1SqAMrP2jaQ) shows every screen and state of Fan Monitor, light and dark, with notes on
  how each behaves. Start there before a change to the app's look; the maintainer keeps it in step with the app.

## Outside contributions

Issues are welcome, and so are reports from other Macs: the model, the macOS version and what the fans did help most.
For a large change, open an issue before the pull request, so the work isn't wasted.

A pull request must pass `./check.sh` and CI, and a change to the UI needs the design canvas rule above. A change
that touches fan safety (what the daemon writes to the SMC, when it hands the fans back) gets extra scrutiny and may
take longer. A pull request or a report written with an AI tool is fine if you have read and tested it, and say so.

This is a one-person project, and the maintainer answers in spare time.

## Files

| File | What it is |
|------|------------|
| `smc.h` | SMC access over IOKit and fan helpers, shared by both programs |
| `fancurve.c` | the daemon: control logic and its tests at the top, SMC, sleep, socket and history files below |
| `PROTOCOL.md` | how the daemon and the app talk: profiles, socket commands, status and history file formats |
| `fans.c` | the command-line tool |
| `sim/` | the simulator: `sim.c` and `run.sh` |
| `install.sh`, `uninstall.sh` | service installation |
| `dev.neednerd.fancurve.plist` | the launchd service |
| `dev.neednerd.fancurve.newsyslog.conf` | log rotation: one file a day, three weeks |
| `app/` | Fan Monitor, the menu bar app |
| `app/scripts/` | `run.sh` (local build), `release.sh` (the signed disk image), `bundle.sh` (the version), `icon.sh` + `icon.swift` (the app icon and the disk image's background), `preview.sh` (renders), `readme-images.sh` (the documentation's images), `guard-list.sh` (what the memory guard watches) |
| `app/LaunchDaemons/` | the launchd service inside the released app, for `SMAppService` |
| `docs/` | the user guide, the FAQ and these developer notes; `docs/img` holds the images `readme-images.sh` draws |

## Tests

```sh
cc -DTEST -Wall -Wextra -o fancurve-test fancurve.c && ./fancurve-test   # unit tests of the control logic
sim/run.sh                                                               # the whole daemon against a simulated Mac
bash fuzz/run.sh replay                                                  # protocol and ring corpus under ASan/UBSan
```

`sim/run.sh` builds the real `fancurve.c` around a fake SMC, clock, power source and `pmset`, and drives it through
the socket: profiles, manual mode, max cooling, sleep and Power Nap, the history files, a restart, and quiet during
calls (lease, expiry, max cooling, the energy mode across a power-source or profile change and a crash). Then it runs
it against the SMC of other Macs: an M4 laptop that needs `Ftst` (and one whose `Ftst` won't go back to 0, can't be
read, or comes with a fan that can't be driven or held at full speed; the time any fan spends driven by nobody is
measured on the virtual clock and the order of the writes that give the fans back is watched), a
one-fan M1, a MacBook Air without fans, a Mac without the mode key, one that refuses manual mode and one whose
sensors start answering 0, an M6 laptop and Mac mini, a MacBook Neo with and without a fan (all three by
research), and a Mac with ten fans. `stall` is the 16" M1 Pro with a restart lag: a fan taken back while it still
coasts after a hand-back reads 0 rpm until the coast is over, so the daemon must find it not turning, drive it at its
maximum without ever leaving it to nobody, and say so, also across an unreadable mode or rpm, a sleep and a gap in the
cycles; `stall-m4` is the same on the M4 laptop with `Ftst`. `levels` runs the curves on that M1 Pro's fans (1499 to
4296 and 4744 rpm): each fan's own levels (the curve's rpm for those under its maximum, the others spread below
it), written per fan, in the state, the log and the history, a profile change that never makes a fan louder on
its own levels, and manual mode unchanged. `levels-bad` feeds it limits that
are not plausible (a maximum that is not a number, 65535, 900) and one that cannot be read: a fan that never had good
ones is not driven, not even at max cooling, one that had them keeps them for its levels, max cooling and manual, and
the log says the wrong ones at most once an hour. `m4-limits` is the M4 laptop with a maximum of 65535 from the start:
with `Ftst` no fan is taken (no unlock, no write, at max cooling too) until the limits read right, then both are.
On the M4 laptop the two fans have different maximums (5777 and 6100 rpm), so max cooling, the hold at maximum and
each level show which fan got which. It counts the calls to the SMC: one per sensor per cycle, since the type and
size of a key are asked once. Two more scenarios use fake processes and a fake battery: the way down with a process
at work, done, or nobody to name, on a cool chip and after a profile change (plus the history file carried over from
the one-hour format and keep-awake on battery), and the selected energy mode across calls, source changes, refusals, external edits and restarts,
also on a Mac without High Power, whose fake `pmset` has only `lowpowermode`.
A five-second hang checks fan and socket progress. Further scenarios exercise migration from older settings and
history files, interruption during ring migration, and fan-first handback on SIGTERM. `lid` reads the lid, the
battery, the console user and the boot session from fakes, and checks the verified sleep and L3's record;
`lid-l1-cooled` is a closed Mac that Low Power cools, and `lid-arm-peak` one that stays armed through peaks of heat;
`lid-spike`, `lid-trip`, `lid-burst` and `lid-replay` (the readings of a real load test) check that Low Power gets its
minute before sleep, `lid-spike-one` that one hot reading turns it on and never leads to sleep, and
`lid-spike-refused`, `-timeout`, `-no-read`, `-late`, `-low-on` and `-maxc` that nothing else waits; in
`lid-spike-blind` and `-noline` (also `-hot`) a read of the modes fails in that minute, in `-lost` it shows another
mode; in `lid-spike-reread` and `-unknown` a read that failed is made again soon, and a bounded number of times;
`lid-dock` is a closed Mac with an external display, where L1 ends once it is cool: the heat that comes back then or
again and again (`-refused`, `-inflight`, `-rounds`), a steady load whose temperature follows the energy mode and must
not lead to sleep (`-load-<own mode>-<Low Power>`, in °C), the display, the lease, the lid, a call and a choice that
change meanwhile (`-unplug`, `-lease`, `-open`, `-call`), a sleep after which the display has to be reported again
(`-woke`), and a daemon that starts there (`-crash`, `-restart`); the `lid-other-` and `lid-guard-other-` scenarios
add an app that prevents sleep, whose plain requests are dropped; `dev`
builds the daemon with `-DDEV_PROBES` and runs its commands (root and the trusted app only) and the lid ladder, with no
SMC write. `install.sh`'s check of the folders on the way to the programs runs on temporary folders and on the real
`/usr/local/libexec`. The `fans` program runs on the same fake SMC. The slowest stop (ten fans that don't answer) is
measured and compared with the time launchd allows in the two plists. Last, `uninstall.sh` itself runs on a fake disk
with a fake `launchctl`, `pmset` and `fans`. It needs no `sudo` and touches nothing outside a temporary folder; time is
virtual, so a run takes well under a minute.

Power history tests cover minute aggregation and record sentinels. The simulator checks real zero watts on battery,
missing minutes during sleep, wraparound at 10,080 records, startup file replacement and desktop behaviour. It
also checks authorized and denied power history deletion and its removal by the source uninstaller. The fuzz corpus
includes the deletion command and power history headers and records.

Run the app tests with `cd app && swift build && swift test`. The Swift tests cover the power ring reader, chart gaps,
the battery summary and navigation. `app/scripts/preview.sh <folder>` renders every view, light and dark, to PNG
without launching the app.
`app/scripts/guard-list.sh 5 --any-command` lists for five seconds, without stopping anything, the processes the
runaway-process guard would watch.

## Checking a contribution

Run `./check.sh` before committing. Enable the included pre-commit hook once per clone with
`git config core.hooksPath .githooks`. It checks the staged file contents for credentials and local identifiers.
A finding names the file, line and kind. Append `leak-guard: allow` and a short reason on the same line for
a reviewed false positive. Sensitive filenames are always reported. Add private literal strings, one per line,
to `.git/info/leak-patterns`. The guard also uses Gitleaks when installed.

Every run also builds the release daemon and fails if it holds the dev build's commands or paths (`-DDEV_PROBES`,
`scripts/dev-daemon.sh`, see `PROTOCOL.md`, "The dev build").

`./check.sh --all` also scans the working files a commit could hold (tracked, or untracked and not ignored) and
patches on every local Git ref. Files Git ignores, such as build output, are not read: a forced add puts one in
the index, where it is checked like any staged file. Historical findings are advisory. Review any affected commit
before deciding whether to rotate a credential or change history.

The full check also runs a short resource soak on macOS. Before a release, run `./check.sh --soak` for the
long version. Both use a private simulated daemon, the CLI on simulated hardware and a headless harness
linked to the app. They run Apple's `leaks` and check memory, descriptors, threads and children after warm-up.
A failed soak prints the directory containing its samples and native reports.

GitHub runs `./check.sh --all` on a clean Apple Silicon Mac for every push to `main` and every pull request
(`.github/workflows/ci.yml`), and a pull request needs it to pass before it is merged. CodeQL scans the C and Swift
code on the same events and once a week (`codeql.yml`); its results are under **Security › Code scanning**.
Dependabot opens pull requests for new versions of Sparkle and of the workflows' actions. When GitHub finds no free Apple Silicon Mac and cancels a job before it starts,
`retry.yml` runs it again, up to 3 attempts; a real failure on `main`, or 3 attempts with no Mac, opens an issue
labelled `ci-alert`, which a later passing run closes. Releases are not built
there: see [Releasing](docs/RELEASE.md).

To measure the installed programs over a day, run `app/scripts/soak.sh 5 289 fan-memory.csv`. The arguments
are minutes between samples, sample count and a new CSV path. The script uses read-only process counters
and `ps` with ordinary user permissions. Missing processes and inaccessible counters have empty fields.
On completion or Ctrl-C it prints growth per day separately for each PID and start time.

## The documentation's images

Every image in `README.md` and `docs/` comes from `app/scripts/readme-images.sh`, which renders the app's own views
with sample data (`preview.swift --readme`) and draws the icon from `icon.swift`. A change to the UI that alters
one of those images reruns the script in the same change; commit `docs/img` with it.
