# mac-fans

Fan control for Apple Silicon MacBook Pros, in plain C with no dependencies:

- **`fancurve`**, a small root daemon that spins the fans up *earlier and in small steps* than macOS does, so the
  chip runs cooler at low fan speeds; full speed only under heavy, sustained load. It has three fan profiles, a manual
  mode with a timer, and keeps the Mac awake while the chip is hot.
- **`fans`**, a command-line tool to read the fans or set them by hand.

New code comments and log messages are in English.

**Status: early.** Developed on a single MacBook Pro 16" M5 Pro. The control logic has unit tests and has been
through several code reviews, but the service has not yet run for long on real hardware.

## Why

macOS's own fan curve is very defensive. On a MacBook Pro 16" M5 Pro under full load the fans stay at their
minimum until the hottest chip sensor reaches about 99 °C, and the chip settles around 102-103 °C with the fans at
~2,500 rpm out of 5,300-5,700.

Worse, during Power Nap (DarkWake) macOS keeps the fans quiet. If a long build was running when the Mac went to
idle sleep, it resumes in DarkWake at full load with silent fans, and within seconds the Mac falls into a
*Thermal Emergency Sleep* loop: the screen keeps turning off and on. `pmset -g log` shows it.

`fancurve` keeps Apple's automatic control while the chip is cool and takes over earlier when it heats up.

## How it works

Every 5 s it reads the hottest chip sensor from the SMC (CPU cores, GPU, SoC hot spots: 138 sensors on an M5 Pro)
and smooths it over about 30 s. This is the default profile, `moderate`:

| Smoothed temperature | Fans                     |
|----------------------|--------------------------|
| below 68 °C          | Apple's automatic control |
| 68-75 °C             | 2,500 rpm                |
| 75-82 °C             | 3,200 rpm                |
| 82-88 °C             | 4,000 rpm                |
| 88-94 °C             | 4,800 rpm                |
| 94 °C and above      | maximum                  |

- It goes up at once and comes down one level at a time, never from full speed to off in one step, once the
  temperature has been at least 4 °C below the threshold for a while and the current reading allows the lower level
  too. How long that while is depends on who made the heat:
  - `fancurve` notes the process using the most CPU when the fans go up (all the processes with the same name
    together, at least a core and a half: a build, an export). While it is still at work the upper levels descend
    one every 3 minutes, however cool the chip gets in between;
  - once it has finished or exited, the fans start coming down at once, one level every 20 seconds;
  - with nobody to name (many small loads, Power Nap) the first level goes after 3 minutes, or 1 minute when the
    temperature has dropped by two levels or more, as it always did; then one level every 30 seconds;
  - the lowest speed is kept for 90 seconds before the fans go back to Apple, so they don't start again a minute
    later.
- **When in doubt, louder:**
  - it doesn't take a fan below Apple: if Apple already spins it at least as fast as the curve wants, the fan stays
    with Apple. Once a fan is on the curve, what Apple would do is no longer visible (the SMC doesn't say), so from
    then on the curve decides until it gives the fan back;
  - **max cooling:** a reading of 105 °C or more twice in a row means full speed until the chip is below 100 °C;
  - three failed sensor readings in a row also mean full speed (a reading fails when more than a quarter of the
    sensors don't answer or give impossibly high values, or when fewer than a third give a value at all; a sensor
    at 10 °C or less is one that is switched off, as idle cores are on some chips). The switched-off ones are always
    the same, so a reading also fails when the sensors that give a value drop below half of those `fancurve` found
    when it started: an SMC that answers 0 for part of the sensors doesn't go unnoticed.
- **Sleep:** before the Mac sleeps it hands the fans back to Apple, so they don't keep spinning in a bag.
- **Wake, including Power Nap:** macOS sends no notification when it wakes for Power Nap (DarkWake), and none when
  it goes back to sleep from one. `fancurve` notices any wake within a second from the system clocks and takes
  control again, because DarkWake is exactly where Apple keeps the fans quiet under load. The price: if the chip was
  hot during a DarkWake, the fans may keep spinning through the following sleep, until the next wake.
- **Start and wake:** after starting or waking it takes 5 readings one second apart and then uses their average.
  Meanwhile it never goes above the level it had before sleep, so a short spike doesn't turn the fans on, and it
  goes below only as far as the highest of those readings allows, so a single low reading doesn't turn them off.
- **Stop:** when it stops (uninstall, `Ctrl-C`, `Ctrl-Z`, SIGTERM) it gives the fans back to Apple. If the SMC
  refuses, it sets them to maximum rather than leaving them low. It also puts back the energy mode temporarily changed for a call, so stopping the service by any means leaves
  the Mac as it was found, or in the energy mode you chose in Settings.

## Profiles

One profile for the power adapter and one for the battery; the active one follows the power source. The default
is `moderate` for both. The menu bar app sets them.

| Profile | Fan control |
|---------|-------------|
| `apple` | Apple's automatic control |
| `moderate` | the curve above |
| `aggressive` | 2,800 rpm from 62 °C, 3,500 from 68 °C, 4,300 from 74 °C, 5,000 from 80 °C and maximum from 86 °C, averaged over about 15 s |

- With the Apple profile `fancurve` leaves the fans to macOS while the Mac is awake, with two exceptions
  that hold with every profile: max cooling (105 °C twice in a row: full speed until below 100 °C) and three failed
  sensor readings. Then it takes the fans to maximum, and gives them back when it is over. During Power Nap
  (DarkWake) they follow the `moderate` curve with all its rules, because that is where macOS keeps the fans quiet
  under load.
- **Settings › Energy › Energy mode** sets Automatic, Low Power or High Power independently for the adapter and battery,
  using the same settings as System Settings › Battery. The menu shows the mode macOS last reported and indicates
  a pending change. If macOS refuses a mode, Settings shows the error. A quiet call temporarily requests Automatic
  on the source in use. Your choice returns when the call ends. Changing it directly in System Settings during
  a call releases that source for the rest of the call.
- On upgrade, the former Low Power and High Power fan profiles become Apple. Their energy mode becomes the choice
  for that source, preserving an explicit choice already on disk. A fan profile change leaves energy settings alone.

**Manual mode:** the app can pin both fans at a percentage of their range (0 % = minimum, 100 % = maximum), for a
set time or until you switch back. It ends on its own when the timer expires, when you pick a profile, or when max
cooling starts: then the fans go to maximum, manual stays off and the app notifies you. If the sensors stop
answering the fans go to maximum until they are back. Manual survives sleep, but not a restart of the service;
during Power Nap it is suspended and the profile runs instead, so the fans are never left pinned in a closed Mac.

**Keep awake while hot:** while the smoothed temperature is 68 °C or more, `fancurve` keeps the Mac from going to
idle sleep (the display still sleeps), which is what leads to the DarkWake overheating described above. It lets go
once the temperature has been below 64 °C for 3 minutes, or when you turn the setting off in the app. On battery it
does this only while the battery is above 20 %. The panel explains when low or unknown charge pauses this setting. Closing the lid still puts the Mac to sleep.

**Quiet during calls:** while a browser (Chrome and its installed web apps, Safari, Arc, Firefox, Edge, Brave) or a
call app (Zoom, FaceTime, Teams, Slack, Discord, Webex, WhatsApp) uses the microphone, Fan Monitor can hand the fans
to Apple and set the energy mode of the power source in use to Automatic, and put the profile, manual mode and the
energy mode back when the call ends (15 s after the microphone is free). Settings › General › During calls: **Ask** (the
default), **Always** or **Off**.

- With Ask, a notification, a "1" next to the temperature in the menu bar and a card at the top of the panel offer
  **Quiet Fans** and **Not Now**; Not Now is not asked again for the same call. How long the notification stays on
  screen, and whether its buttons show without hovering, is the alert style you chose for Fan Monitor in System
  Settings › Notifications: Persistent keeps it until you answer.
- Max cooling and failed sensors still send the fans to maximum during a quiet call.
- Quiet is a lease the app renews every minute: if Fan Monitor quits or crashes, `fancurve` puts everything back by
  itself within 150 s. The energy mode from before the call is saved first, so a crash or a restart of the service
  still restores it.
- Fan Monitor only reads which apps Core Audio lists as recording (macOS 14.2 or later; on 14.0 and 14.1 it only
  knows that some app is recording). It never opens the microphone, so macOS asks for no permission and shows no
  orange dot for it. Safari records in a shared WebKit process: a web page recording inside another app also counts
  and is called Safari.

**History:** `fancurve` keeps temperatures and fan speeds (every 5 s for the last 24 hours, every minute for 7
days), events, and the processes that used the most power each minute, in fixed-size files in `/var/db/fancurve`,
about 5.4 MB in all. They never grow.

Anyone can read the status. The bundled service accepts changes from root and the Developer ID release of
Fan Monitor signed by team `V82MZ523W9`. The app proves its identity over `/var/run/fancurve.sock`. [Protocol](PROTOCOL.md)

## Requirements

- A Mac with Apple Silicon. Tested on a MacBook Pro 16" M5 Pro (Mac17,8) with macOS 26.5; for the others see
  [Compatibility](#compatibility). Intel Macs are not supported: the code does not compile for them.
- macOS 14 or later for the disk image and the menu bar app.
- To build from source, the Xcode Command Line Tools, for the C compiler: `xcode-select --install`.
- Administrator rights: writing to the SMC needs root.

## Compatibility

Only the MacBook Pro 16" M5 Pro has been tested. The rest comes from SMC dumps of other Macs
([iSMC](https://github.com/dkorunic/iSMC)) and from the code of tools that drive their fans
([Stats](https://github.com/exelban/stats), [macos-smc-fan](https://github.com/agoodkind/macos-smc-fan), the Asahi
Linux `macsmc-hwmon` driver), read in December 2026. `fancurve` asks the SMC what the Mac has instead of assuming
it, and when the SMC refuses it leaves the fans to Apple and says so.

| Mac | Status | Notes |
|-----|--------|-------|
| MacBook Pro 14"/16" M5 Pro, M5 Max | tested (16" M5 Pro) | mode key `F0md`, written directly |
| MacBook Pro 14" M5, Mac Studio M4 Max | by research | same keys as the tested Mac |
| MacBook Pro M6, M6 Pro, M6 Max, Mac mini M6, iMac M6 | by research | Stats (the only source) treats them like the M5: `F0md`, no `Ftst`. Their sensors (super, performance and efficiency cores, GPU) are all covered. Simulated, never run on one |
| MacBook Neo (A18 Pro) | by research | 8 chip sensors, all covered. Nobody says whether it has a fan: with one it is driven like the M5's, without it is like a MacBook Air. Both simulated |
| MacBook Pro M1, M1 Pro, M1 Max, M2 Pro | by research | mode key `F0Md`, written directly (others do it on M1 Pro) |
| MacBook Pro M3 Pro/Max, M4, M4 Pro/Max | by research | macOS holds the fans: unlocked with the key `Ftst`, about 5 s each time `fancurve` takes them. Others do it on M4 Pro/Max; on M3 nobody has confirmed it |
| Mac mini M4, M4 Pro | by research | `F0Md`, no `Ftst`: a direct write is expected to work |
| Mac mini M1/M2, Mac Studio M1/M2/M3, MacBook Pro M2 and M3 (base), iMac (M1 to M4), Mac Pro | unknown | no dump of their fan keys; the sensors of their chips are covered, except M2 Ultra and M3 Ultra |
| any Mac with 3 to 10 fans | by research | every fan is driven and recorded (the limit was 4, and the history kept the first two); only simulated: the tested Mac has two |
| MacBook Air | by research | no fans: `fancurve` only records temperatures and processes, the app says "This Mac has no fans" |
| Intel | not supported | other value formats (`fpe2`), mode keys (`FS! `) and sensors |

What is known not to be perfect:

- On M3 and M4 laptops macOS may refuse to let go under heavy load, and with macOS 27 on an M4 Pro it was seen
  taking the fans back after a few seconds. `fancurve` then stops for 10 minutes and the fans stay with Apple;
  during max cooling it doesn't stop and keeps trying.
- On those laptops, while `Ftst` is 1 macOS drives no fan, so `fancurve` keeps every fan in manual: a fan it cannot
  drive there (mode or target unreadable, manual refused) sends all of them back to macOS at once. A read of `Ftst`
  that fails is never taken for 0. If `Ftst` won't go back to 0 when the fans should return to Apple, they stay in
  manual at full speed (`Ftst does NOT return to 0` in the log) until it does or the Mac restarts: no profile, no
  manual setting and no restart of `fancurve` lowers them meanwhile. A fan that cannot be held at full speed in
  that state is named in the log every minute (`is NOT held at maximum`), and the Mac is kept from idle sleep
  while it lasts; closing the lid still sleeps it, after 10 s of retries.
- The curves are in rpm of the 16" MacBook Pro. Each speed is kept within the fan's own range, so on a Mac mini
  (maximum 4,900 rpm) the upper levels are simply the maximum, and on a 14" (minimum 2,317) the first level is
  close to the minimum.
- History shows each recorded fan, up to ten. Older history contains speeds for the first two.
- `Tm0P`, which Stats calls "Mainboard", counts as a chip sensor where it exists (it does not on the M5 Pro): the
  temperature used is the highest sensor, so it can only make the fans louder, and a board is cooler than the cores.

On a Mac that has never been tried, look first at `./fans` (fans, limits, mode key, `Ftst`) and at `./fancurve`
without `sudo`, which reads everything and writes nothing: it prints the fans, how many chip sensors it found and
how many give a value, the hottest one and what it would do. After installing, the same facts are in the second
line of the log (`SMC: …`); `macOS does not give up the fans` and `write failed` are the lines that say the fans
stayed with Apple.

## Install

### From the disk image

1. Download `Fan-Monitor-<version>.dmg` from the [releases](https://github.com/filnik/mac-fans/releases), open it
   and drag **Fan Monitor** to Applications. It is signed with a Developer ID and notarized by Apple.
2. Open Fan Monitor from Applications: the chip temperature appears in the menu bar, and the app registers the fan
   service by itself. It does so only from Applications, only in the Developer ID build, only when no source install
   is present and no service is registered yet, and never again after you press **Remove**: from then on it waits for
   **Install…** under *Settings › Service › Fan service*.
3. macOS shows "Background item added" and waits for an administrator: turn Fan Monitor on in System Settings ›
   General › Login Items & Extensions. Meanwhile the panel's footer says *Waiting for approval*, and its
   **Login Items…** button opens that page. Once allowed, fancurve starts and the section says *Running*.

`fancurve` lives inside the app (`Contents/MacOS/fancurve`) and macOS starts it from there at every boot, as root, so
keep the app in Applications. After replacing the app, **Settings › Service › Fan service › Update** starts the bundled
service if automatic updates are off. If the service is registered but stays stopped after moving or updating
the app, choose **Repair**.
For a source installation, Settings shows the install command to run from the updated source tree.

**Remove** stops the service. The daemon hands the fans back first, then finishes any energy restore from a call.
The app checks both results. It reports a fan still held or unreadable and an energy mode it could not confirm.
The settings, the history
and the logs stay on disk; to delete them:

```sh
sudo rm -rf "/Library/Application Support/fancurve" /var/db/fancurve /var/log/fancurve.log* /var/log/fancurve.err*
```

Installed this way there is no `fans` tool and no `newsyslog` rule: the log grows by a few tens of KB a day, and
`fancurve` itself starts a new file at 50 MB (the old one becomes `fancurve.log.old`, replacing the one before).
`/var/log/fancurve.err`, where only a crash writes, gets the same at 1 MB when `fancurve` starts
(`fancurve.err.old`). A file that cannot be renamed is emptied instead, so the logs never take more than about
100 MB and 2 MB. Either way the log says so, with the size before and, for an emptied file, the error.

### From source

```sh
git clone https://github.com/filnik/mac-fans.git
cd mac-fans
cc -O2 -framework IOKit -o fancurve fancurve.c && ./fancurve   # optional: without sudo it only reads and says what it would do
sudo ./install.sh
```

Source installs accept changes only from root by default. To enable the local app, build it first, then name
the build you reviewed. Run these commands from the repository root:

```sh
app/scripts/run.sh
sudo ./install.sh --trust-app "app/dist/Fan Monitor.app"
```

The installer pins the designated code requirement in a root-owned file. For an ad-hoc app this is the hash
of that specific build. Repeat the install after rebuilding. Running `sudo ./install.sh` without the option
revokes the pin. Reading temperatures, fan speeds and history remains available to everyone.

`install.sh` does five things, in order:

1. Checks the way to the programs: `/`, `/usr`, `/usr/local` and `/usr/local/libexec` (those that exist) must each
   be a real folder, not a symbolic link, owned by root, that neither its group nor everyone can write to, with no
   access control list that lets somebody else change it. Whoever can change one of them could swap the program
   launchd runs as root. If one is not, it says which and why and stops: nothing is built, stopped or changed.
2. Compiles the programs and runs the unit tests. If anything fails it stops before touching the running system.
3. Stops the installed version, if there is one.
4. Installs the programs in `/usr/local/libexec`, owned by root, the service in
   `/Library/LaunchDaemons/dev.neednerd.fancurve.plist` and the log rotation in `/etc/newsyslog.d`, and creates
   `/var/db/fancurve` (history) and `/Library/Application Support/fancurve` (settings).
5. Starts the service. From then on it starts at every boot.

Check that it is running:

```sh
tail -f /var/log/fancurve.log
```

```
02/12 14:03:11 start: 2 fans, 138 chip sensors
02/12 14:03:12 average pending, reading 52.4 °C (TVD0) -> automatic, rpm 0/0
02/12 14:03:16 average 52.1 °C, reading 51.9 °C (TCMb) -> automatic, rpm 0/0
02/12 14:20:41 average 71.3 °C, reading 74.0 °C (TCMb) -> 2500 rpm, rpm 2498/2502 (written)
```

`average` is the smoothed temperature, `reading` the current reading and its sensor, and the last `rpm` pair the actual fan speeds.

macOS's `newsyslog` starts a new log file every day, or sooner past 10 MB, and keeps the last three weeks,
compressed (`/var/log/fancurve.log.0.bz2` … `.20.bz2`); `/var/log/fancurve.err` starts a new one past 1 MB and keeps
five. `fancurve`'s own limits (50 MB and 1 MB, see From the disk image) stay behind them. `fancurve` also keeps its
current state in `/var/run/fancurve.json`, a single ~1 KB file replaced at every cycle, for the menu bar app.

Once installed, the settings and the history survive updates; the chosen profiles are in
`/Library/Application Support/fancurve/settings`.

To update, `git pull` and run `sudo ./install.sh` again.

Use one way or the other, not both: the two services share the label `dev.neednerd.fancurve`, and a second
`fancurve` refuses to start. With the `install.sh` service in place, Fan Monitor from the disk image shows *Installed
with install.sh* and leaves it alone; to let the app install its own, run `sudo ./uninstall.sh` first. The other
way round, `install.sh` refuses to replace a service installed by the app, also one that is registered and not
running yet (waiting for approval in Login Items, or turned off there; it reads `sfltool dumpbtm` for that): remove
it from the app's Settings first. If the app is gone and only its entry is left, `sudo ./install.sh --ignore-app`.

## Reading the logs

`fancurve` writes `/var/log/fancurve.log` (readable without `sudo`), a line per change and a summary every 5 minutes:

```sh
tail -n 50 /var/log/fancurve.log
grep -E 'System Capabilities|Power Nap rules' /var/log/fancurve.log
```

Fan Monitor writes to the unified log, under its bundle id, in the categories `audio`, `service`, `updates`,
`daemon` and `memguard`. Names, paths and macOS's messages show as `<private>`:

```sh
log show --last 1d --predicate 'subsystem == "dev.neednerd.fanmonitor"' --info
log stream --predicate 'subsystem == "dev.neednerd.fanmonitor"' --info
```

The lines that decide the checks still open on a real Mac:

| Check | Where | Line |
|---|---|---|
| DarkWake detection (T01) | `fancurve.log` | `start: System Capabilities …`, `woke after … (System Capabilities …)`, `full wake: System Capabilities … at the notification`, then `System Capabilities 15, graphics on, N s after the full-wake notification` or `System Capabilities still …` |
| Log caps | `fancurve.log`, `fancurve.err` | `fancurve.log was N bytes: it is now fancurve.log.old…` or `…could not become fancurve.log.old (<error>): emptied`; the same with `fancurve.err` |
| A pmset write that timed out (E01) | `fancurve.log` | `power mode (ac): pmset timed out writing powermode N (attempt 1)…`, then `…in effect after N attempts (M timed out)…` or `…stopped writing powermode N…: <why>` |
| The first read after a restart (E02) | `fancurve.log` | `power mode (ac) at start: macOS has powermode N: <what and why>` |
| Microphone and Core Audio (S02) | `audio` | `Core Audio read failed: <what>, OSStatus N`, `microphone reading unknown (was …)`, `microphone reading known again: … after N s unknown` |
| Service install and updates (S01) | `service` | `register ok: status enabled` or `register failed: SMAppService N, status …`, `automatic service update waits: <why>`, `update: registered again` |
| Sparkle | `updates` | `check started …`, `update found: build N`, `installing build N`, `download of build N failed: …` |
| Commands to fancurve | `daemon` | `<command>: late reply…` or `…not delivered…`, then a count every 10 minutes and `fancurve answers again after N timeouts…` |

## Menu bar app

`app/` holds **Fan Monitor**, a small menu bar app (Swift, macOS 14 or later) that shows the chip temperature in the
menu bar: orange while `fancurve` spins the fans above Apple, red during max cooling. Its panel has four tabs:

- **Overview**: average and current temperature, where it sits on the curve, and each fan's min, current and max
  speed with who controls it; the profile for each power source, manual control with a timer, keeping the Mac
  awake while hot, and what the curve is waiting for before lowering the fans;
- **Sensors**: all the chip sensors, hottest first, with model-specific names and their raw SMC keys;
- **History**: temperature and fan speeds, from the last 10 minutes to the last 7 days. The app reads new samples incrementally;
- **Processes**: what uses the most power now, with Quit and Force Quit for your own processes, and over time.

The gear in the footer opens **Settings**, in five tabs: **General** (language, keep awake, calls), **Energy**
(profile by power source, energy mode), **Processes** (runaway processes), **Service** (fan service, updates) and
**About** (version, donations, Report a Problem…). ⌘1 to ⌘5 switch tabs. The gear opens the tab used last; **Set up…**
opens Service and the profile menu's **Settings…** opens Energy.

It reads the fans and sensors straight from the SMC (no administrator rights needed) and `fancurve`'s state and
history from `/var/run/fancurve.json` and `/var/db/fancurve`. Changes require an authorized build of the app. Without `fancurve` it still shows the fans and the sensors.

```sh
cd app
scripts/run.sh --open     # builds dist/Fan Monitor.app (without fancurve inside), signs it for this Mac and starts it
swift test                # unit tests
```

### Crash reports

At startup the app looks for new local crash reports from Fan Monitor or fancurve. Once you are available it offers
each crash once. **Review Report…** opens the scrubbed report for that incident. **Don't Ask Again** turns off
future offers. Opening or reviewing an offer processes the report on your Mac. The app keeps the identifiers of the
last 200 offered reports in a local SQLite index under `~/Library/Application Support/FanMonitor/`.

### Runaway processes

Both switches in Settings › Processes are off by default. **Stop runaway commands** checks once a second. A command qualifies
at 20 GiB of physical footprint with at least 6 GiB of growth over five seconds, or at 30 GiB at any growth rate.

- **Only commands from AI agents** watches commands launched by Claude Code or Codex. Watched commands remain
  eligible after their agent exits.
- **Any command** also watches your shell and terminal commands. Fan Monitor protects GUI apps, system processes,
  other users' processes, itself and the agents. If it cannot establish that the candidate is eligible, it skips it.
- While memguard is running, it handles agent commands. You can still select **Any command** to cover the others.

A stop is immediate. Its notification names the command. The private local file
`~/Library/Logs/FanMonitor/guard.log` records its memory, growth, full command and parent chain. Past 5 MB the file
becomes `guard.log.old`, replacing the previous one, and a new one starts. Both are readable only by you.
**Warn about any process whose memory explodes** issues a notification after two qualifying readings.
`app/scripts/guard-list.sh 5 --any-command` lists candidates for five seconds in dry-run mode.

## Uninstall

A service installed from the app goes with **Remove** in the app's Settings (see Install). One installed with
`install.sh`:

```sh
sudo ./uninstall.sh
```

It stops the service and at once puts the fans back in automatic (`fans auto`), whatever happens next. Then it puts
back the energy mode if `fancurve` had changed it and could not put it back itself (the mode you chose in Settings,
if any, else the one it found), reading it back to check, and removes the programs, the service, the log rotation, the
settings and the history. If the energy mode cannot be put back it stops before removing anything: run it again. If
the fans do not read as automatic it says that too, and exits with an error. It does not touch a service installed
by the app, nor the settings and the history when nothing of `install.sh` is on the Mac. The logs stay in
`/var/log/fancurve.log*`, and the lock file `/var/run/fancurve.lock` stays too (removing it would let a second copy
start next to one started by hand).

## Manual control

```sh
cc -O2 -framework IOKit -o fans fans.c
./fans              # speed, target, limits and mode of each fan, and which SMC keys this Mac uses
sudo ./fans max     # all fans to maximum
sudo ./fans 3000    # all fans to 3000 rpm (kept between each fan's minimum and maximum)
sudo ./fans auto    # back to Apple's automatic control
```

While the service is running it takes the fans back within 5 seconds, so uninstall it before setting them by hand.
On M3 and M4 laptops `fans` asks macOS to let go (`Ftst`) and waits up to 30 s: it reports success only with every
fan in manual at the speed asked, and otherwise, or when interrupted (Ctrl-C, SIGTERM), hands all of them back to
macOS before it ends. If `Ftst` cannot be cleared it leaves them at full speed and says which fan, if any, it
could not put there.

## Tips

- On AC power, `sudo pmset -c sleep 0` stops idle sleep during long builds, which is what triggers the DarkWake
  overheating. The display still turns off.
- High Power mode (`pmset powermode 2`) uses the fans for performance, not cooling: in tests the chip stayed
  around 102 °C even with the fans at maximum. Choose Apple to let macOS set the fan speed, or choose a curve to use its speeds in this energy mode.

## Safety

`fancurve` writes to the SMC, the chip that drives the fans. It hands the fans back to Apple whenever something
fails, before sleep and when it stops. If anything is ever left in a strange state, `sudo ./fans auto` or a
restart puts everything back. macOS's own thermal protection keeps working regardless. Use it at your own risk:
see the license.

## Development

```sh
cc -DTEST -Wall -Wextra -o fancurve-test fancurve.c && ./fancurve-test   # unit tests of the control logic
sim/run.sh                                                               # the whole daemon against a simulated Mac
```

`sim/run.sh` builds the real `fancurve.c` around a fake SMC, clock, power source and `pmset`, and drives it through
the socket: profiles, manual mode, max cooling, sleep and Power Nap, the history files, a restart, and quiet during
calls (lease, expiry, max cooling, the energy mode across a power-source or profile change and a crash). Then it runs
it against the SMC of other Macs: an M4 laptop that needs `Ftst` (and one whose `Ftst` won't go back to 0, can't be
read, or comes with a fan that can't be driven or held at full speed; the time any fan spends driven by nobody is
measured on the virtual clock and the order of the writes that give the fans back is watched), a
one-fan M1, a MacBook Air without fans, a Mac without the mode key, one that refuses manual mode and one whose
sensors start answering 0, an M6 laptop and Mac mini, a MacBook Neo with and without a fan (all three by
research), and a Mac with ten fans. It counts the calls to the SMC: one per sensor per cycle, since the type and
size of a key are asked once. Two more scenarios use fake processes and a fake battery: the way down with a process
at work, done, or nobody to name (plus the history file carried over from the one-hour format and keep-awake on
battery), and the selected energy mode across calls, source changes, refusals, external edits and restarts.
A five-second hang checks fan and socket progress. Further scenarios exercise migration from older settings and
history files, interruption during ring migration, and fan-first handback on SIGTERM. `install.sh`'s check of the folders on the way to the programs
runs on temporary folders and on the real `/usr/local/libexec`. The `fans` program runs on the same fake SMC. The slowest stop
(ten fans that don't answer) is measured and compared with the time launchd allows in the two plists. Last,
`uninstall.sh` itself runs on a fake disk with a fake `launchctl`, `pmset` and `fans`. It needs no `sudo` and
touches nothing outside a temporary folder; time is virtual, so a run takes well under a minute.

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
| `app/scripts/` | `run.sh` (local build), `release.sh` (the signed disk image), `bundle.sh` (the version), `icon.sh` + `icon.swift` (the app icon and the disk image's background), `preview.sh` (renders), `guard-list.sh` (what the memory guard watches) |
| `app/LaunchDaemons/` | the launchd service inside the released app, for `SMAppService` |

## Checking a contribution

Run `./check.sh` before committing. Enable the included pre-commit hook once per clone with
`git config core.hooksPath .githooks`. It checks the staged file contents for credentials and local identifiers.
A finding names the file, line and kind. Append `leak-guard: allow` and a short reason on the same line for
a reviewed false positive. Sensitive filenames are always reported. Add private literal strings, one per line,
to `.git/info/leak-patterns`. The guard also uses Gitleaks when installed.

`./check.sh --all` also scans the working files a commit could hold (tracked, or untracked and not ignored) and
patches on every local Git ref. Files Git ignores, such as build output, are not read: a forced add puts one in
the index, where it is checked like any staged file. Historical findings are advisory. Review any affected commit before deciding whether to rotate a credential or change history.

The full check also runs a short resource soak on macOS. Before a release, run `./check.sh --soak` for the
long version. Both use a private simulated daemon, the CLI on simulated hardware and a headless harness
linked to the app. They run Apple's `leaks` and check memory, descriptors, threads and children after warm-up.
A failed soak prints the directory containing its samples and native reports.

To measure the installed programs over a day, run `app/scripts/soak.sh 5 289 fan-memory.csv`. The arguments
are minutes between samples, sample count and a new CSV path. The script uses read-only process counters
and `ps` with ordinary user permissions. Missing processes and inaccessible counters have empty fields.
On completion or Ctrl-C it prints growth per day separately for each PID and start time.

## Updates

The Developer ID app asks on its second launch whether Sparkle may check for updates. Until you agree,
only pressing **Settings › Service › Updates › Check for Updates…** starts a check. That button shows the available
release and lets you choose when to install it.

Turn on **Automatic updates** for scheduled checks, downloads and installation. Turn it off to stop both
background checks and downloads. If you chose checks alone in Sparkle’s permission window, Settings shows
**Checks only** with a mixed checkbox. Select it to enable installation, then clear it to disable all checks.

Checks contact `https://updates.neednerd.dev/fan-monitor/appcast.xml`, which redirects to GitHub Releases.
The feed and downloads use HTTPS. The servers see the usual connection information, including the IP address.
System profiling is off. Fan Monitor sends no hardware profile, sensor readings, process names or logs.
Apple notarizes the Developer ID release, and Sparkle verifies the final disk image’s EdDSA signature before extraction.

When automatic updates are on, the updated app also replaces its older registered fan service through the same
**Update** flow. It waits for calls and manual fan settings to end. Source installations use `install.sh` as before.
Local and ad-hoc builds keep the updater disabled.

## Release

For the maintainer. `app/scripts/release.sh` builds `app/dist/release/Fan Monitor.app` with `fancurve` inside and
`Fan-Monitor-<version>.dmg`, for Apple Silicon and macOS 14 or later.

Once per Mac:

1. A **Developer ID Application** certificate of the team, which only the Account Holder can create: Xcode › Settings ›
   Accounts › Manage Certificates… › + › Developer ID Application. `security find-identity -v -p codesigning` then
   lists `Developer ID Application: <name> (V82MZ523W9)`.
2. The notary credentials in the keychain, with an app-specific password from account.apple.com (or an App Store
   Connect API key: `--key AuthKey_<id>.p8 --key-id <id> --issuer <uuid>`):

   ```sh
   xcrun notarytool store-credentials fan-monitor-notary --apple-id <Apple ID> --team-id V82MZ523W9
   ```

For each release:

1. Set `VERSION` and raise `BUILD` in `app/scripts/bundle.sh`, the one place they live.
2. `cd app && swift test && scripts/release.sh`
3. Try the disk image on another Mac or another user: drag to Applications, Install…, approve, Remove.
4. Publish the disk image and `appcast.xml` together using the `gh release create` command the script prints.

What the script does, in order:

1. Checks the signing identity and the notary profile, and stops with instructions if one is missing. It only takes a
   Developer ID Application identity of team `V82MZ523W9`;
   `SIGN_IDENTITY` picks one when there are several, `NOTARY_PROFILE` names another profile.
2. Builds the app (release, arm64), runs `fancurve`'s unit tests and compiles it with `install.sh`'s flags plus
   `-arch arm64 -mmacosx-version-min=14.0`.
3. Puts `fancurve` in `Contents/MacOS` and `app/LaunchDaemons/dev.neednerd.fancurve.plist` in
   `Contents/Library/LaunchDaemons`, where `SMAppService` looks for it.
4. Signs Sparkle’s Autoupdate and Updater.app, the framework, `fancurve` and the outer app with the hardened
   runtime and a secure timestamp. Checks the nested signatures and the daemon’s spawn constraint.
5. Sends the app to Apple's notary service (`notarytool submit --wait`) and staples the ticket to it.
6. Builds the disk image with `hdiutil` (the app, a link to /Applications and the window's background) in a
   temporary folder, has Finder lay out its window, compresses it, signs it, notarizes it and staples it, then asks
   `spctl` what Gatekeeper will say.
7. Signs the stapled DMG with the Sparkle EdDSA key in the login keychain. Parses the generated appcast, checks
   its version, build, minimum macOS, download URL and byte length, and verifies its signature against the DMG.
   Both files are then ready in `app/dist/release/`.

The disk image opens as a styled window: a background picture with an arrow, the app on the left and Applications
on the right, 128-point icons, no toolbar or sidebar. The script builds a read-write image with the app, the
`Applications` link and `.background/background.tiff` (@1x and @2x through `tiffutil -cathidpicheck`), has Finder
write the window into its `.DS_Store` with `osascript`, then converts it to UDZO. Finder must be allowed:
System Settings › Privacy & Security › Automation › your terminal (iTerm) › Finder. The script stops when Finder
refuses or another volume named Fan Monitor is mounted (Finder tells disks apart by name); `--adhoc` only warns
and builds a plain window.

The app icon and the window's background are drawn by `app/scripts/icon.swift`, through `app/scripts/icon.sh`, at
every build (the icon; a release also draws the background): offline, the same pixels each time, about a second the
first time and a fifth after that. Nothing
rendered is committed. New art goes in `drawIcon` (the 1024 master on the macOS 26 grid) and `drawBackground`
(the 660 × 392 picture, icons at `DMGLayout`'s points, which `release.sh` uses too).

`scripts/release.sh --adhoc` does the same with ad-hoc signatures and without Apple, to try the bundle and the disk
image on the Mac that built them; its image is `Fan-Monitor-<version>-adhoc-UNSIGNED.dmg`, never the release name. Gatekeeper rejects them anywhere else, and macOS registers a launch daemon only
from a notarized app (`SMAppService.h`), so **Install…** needs the real build.

Not on the Mac App Store: an App Store app must be sandboxed and may not ask for root (App Review Guideline 2.4.5),
and the sandbox refuses AppleSMC, so even a read-only edition would have no sensors and no fans to show.
