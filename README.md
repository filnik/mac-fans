# mac-fans

Fan control for Apple Silicon MacBook Pros, in plain C with no dependencies:

- **`fancurve`**, a small root daemon that spins the fans up *earlier and in small steps* than macOS does, so the
  chip runs cooler at low fan speeds; full speed only under heavy, sustained load. It has five profiles, a manual
  mode with a timer, and keeps the Mac awake while the chip is hot.
- **`fans`**, a command-line tool to read the fans or set them by hand.

Code comments and log messages are in Italian.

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

- It goes up at once and comes down only after the temperature has been at least 4 °C below the threshold for
  3 minutes, or 1 minute when the temperature has dropped by two levels or more, so the fans don't keep changing
  speed but don't stay loud after the load has ended either.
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
  refuses, it sets them to maximum rather than leaving them low.

## Profiles

One profile for the power adapter and one for the battery; the active one follows the power source. The default
is `moderate` for both. The menu bar app sets them.

| Profile | Fans | Energy mode |
|---------|------|-------------|
| `low-power` | Apple's automatic control | Low Power |
| `apple` | Apple's automatic control | as you left it |
| `high-power` | Apple's automatic control | High Power |
| `moderate` | the curve above | as you left it |
| `aggressive` | a faster, louder curve: 62-68 °C 2,800 rpm · 68-74 3,500 · 74-80 4,300 · 80-86 5,000 · maximum from 86 °C, smoothed over about 15 s | as you left it |

- With the three Apple profiles `fancurve` does not touch the fans while the Mac is awake, and none of the rules
  above apply. During Power Nap (DarkWake) they follow the `moderate` curve with all its rules, because that is
  where macOS keeps the fans quiet under load.
- `low-power` and `high-power` set macOS's energy mode for their power source (`pmset powermode`) and put back the
  one they found when you pick another profile. If macOS refuses the mode, the app shows the error. They need a Mac
  whose `pmset -g custom` lists `powermode` (Macs with High Power Mode, like the 16" M5 Pro); on Macs that list only
  `lowpowermode` they do nothing yet and the app says the Mac reports no energy mode.

**Manual mode:** the app can pin both fans at a percentage of their range (0 % = minimum, 100 % = maximum), for a
set time or until you switch back. It ends on its own when the timer expires, when you pick a profile, or when max
cooling starts: then the fans go to maximum, manual stays off and the app notifies you. If the sensors stop
answering the fans go to maximum until they are back. Manual survives sleep, but not a restart of the service;
during Power Nap it is suspended and the profile runs instead, so the fans are never left pinned in a closed Mac.

**Keep awake while hot:** on the power adapter, while the smoothed temperature is 68 °C or more, `fancurve` keeps the
Mac from going to idle sleep (the display still sleeps), which is what leads to the DarkWake overheating described
above. It lets go once the temperature has been below 64 °C for 3 minutes, on battery, or when you turn the setting
off in the app. Closing the lid still puts the Mac to sleep.

**History:** `fancurve` keeps temperatures and fan speeds (every 5 s for the last hour, every minute for 7 days),
events, and the processes that used the most power each minute, in fixed-size files in `/var/db/fancurve`, about
4.6 MB in all. They never grow.

The app talks to the daemon through `/var/run/fancurve.sock`; only administrators can change something. The details
are in [PROTOCOL.md](PROTOCOL.md).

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
| MacBook Pro 14" M5, Mac Studio M4 Max, Mac mini M6 | by research | same keys as the tested Mac |
| MacBook Pro M1, M1 Pro, M1 Max, M2 Pro | by research | mode key `F0Md`, written directly (others do it on M1 Pro) |
| MacBook Pro M3 Pro/Max, M4, M4 Pro/Max | by research | macOS holds the fans: unlocked with the key `Ftst`, about 5 s each time `fancurve` takes them. Others do it on M4 Pro/Max; on M3 nobody has confirmed it |
| Mac mini M4, M4 Pro | by research | `F0Md`, no `Ftst`: a direct write is expected to work |
| Mac mini M1/M2, Mac Studio M1/M2/M3, MacBook Pro M2 and M3 (base), iMac, Mac Pro | unknown | no dump of their fan keys; the sensors of their chips are covered, except M2 Ultra and M3 Ultra |
| MacBook Air | by research | no fans: `fancurve` only records temperatures and processes, the app says "This Mac has no fans" |
| Intel | not supported | other value formats (`fpe2`), mode keys (`FS! `) and sensors |

What is known not to be perfect:

- On M3 and M4 laptops macOS may refuse to let go under heavy load, and with macOS 27 on an M4 Pro it was seen
  taking the fans back after a few seconds. `fancurve` then stops for 10 minutes and the fans stay with Apple;
  during max cooling it doesn't stop and keeps trying.
- On those laptops, while `Ftst` is 1 macOS drives no fan, so `fancurve` keeps every fan in manual. If `Ftst` won't
  go back to 0 when the fans should return to Apple, they stay in manual at full speed (`Ftst NON torna a 0` in the
  log) until it does or the Mac restarts.
- The curves are in rpm of the 16" MacBook Pro. Each speed is kept within the fan's own range, so on a Mac mini
  (maximum 4,900 rpm) the upper levels are simply the maximum, and on a 14" (minimum 2,317) the first level is
  close to the minimum.
- The app's texts say "both fans" also on a Mac with one.

On a Mac that has never been tried, look first at `./fans` (fans, limits, mode key, `Ftst`) and at `./fancurve`
without `sudo`, which reads everything and writes nothing: it prints the fans, how many chip sensors it found and
how many give a value, the hottest one and what it would do. After installing, the same facts are in the second
line of the log (`SMC: …`); `macOS non cede le ventole` and `scrittura non riuscita` are the lines that say the fans
stayed with Apple.

## Install

### From the disk image

1. Download `Fan-Monitor-<version>.dmg` from the [releases](https://github.com/filnik/mac-fans/releases), open it
   and drag **Fan Monitor** to Applications. It is signed with a Developer ID and notarized by Apple.
2. Open Fan Monitor from Applications: the chip temperature appears in the menu bar. Click it, then **Set up…** in
   the footer (or the gear) and **Install…** under *Fan service*.
3. macOS asks to allow the background item: turn Fan Monitor on in System Settings › General › Login Items &
   Extensions (**Login Items…** in the app opens it). It takes an administrator. The section then says *Running*.

`fancurve` lives inside the app (`Contents/MacOS/fancurve`) and macOS starts it from there at every boot, as root, so
keep the app in Applications. To update, replace the app with the new one: the service already running is the old
one until the Mac restarts, or until you press **Remove** and **Install…** again. Do the same if you move the app.

**Remove** stops the service: `fancurve` hands the fans back to macOS and, if a profile had changed the energy mode,
first puts back the one it found (that power source's profile becomes Apple). If it cannot, the service stays: try
again. The app then reads the fans: if macOS stopped `fancurve` before it could hand them back (launchd gives it
30 s), it says the fans may stay at a fixed speed until the Mac restarts. Restart it then. The settings, the history
and the logs stay on disk; to delete them:

```sh
sudo rm -rf "/Library/Application Support/fancurve" /var/db/fancurve /var/log/fancurve.log* /var/log/fancurve.err
```

Installed this way there is no `fans` tool and no `newsyslog` rule: the log grows by a few tens of KB a day, and
`fancurve` itself starts a new file at 50 MB (the old one becomes `fancurve.log.old`).

### From source

```sh
git clone https://github.com/filnik/mac-fans.git
cd mac-fans
cc -O2 -framework IOKit -o fancurve fancurve.c && ./fancurve   # optional: without sudo it only reads and says what it would do
sudo ./install.sh
```

`install.sh` does four things, in order:

1. Compiles the programs and runs the unit tests. If anything fails it stops before touching the running system.
2. Stops the installed version, if there is one.
3. Installs the programs in `/usr/local/libexec`, owned by root, the service in
   `/Library/LaunchDaemons/dev.neednerd.fancurve.plist` and the log rotation in `/etc/newsyslog.d`, and creates
   `/var/db/fancurve` (history) and `/Library/Application Support/fancurve` (settings).
4. Starts the service. From then on it starts at every boot.

Check that it is running:

```sh
tail -f /var/log/fancurve.log
```

```
02/12 14:03:11 avvio: 2 ventole, 138 sensori del chip
02/12 14:03:12 media in calcolo, lettura 52.4 °C (TVD0) -> automatico, giri 0/0
02/12 14:03:16 media 52.1 °C, lettura 51.9 °C (TCMb) -> automatico, giri 0/0
02/12 14:20:41 media 71.3 °C, lettura 74.0 °C (TCMb) -> 2500 giri, giri 2498/2502 (scritto)
```

`media` is the smoothed temperature, `lettura` the current reading and its sensor, `giri` the actual fan speeds.

macOS's `newsyslog` starts a new log file every day and keeps the last three weeks, compressed
(`/var/log/fancurve.log.0.bz2` … `.20.bz2`). `fancurve` also keeps its current state in `/var/run/fancurve.json`, a
single ~1 KB file replaced at every cycle, for the menu bar app.

Once installed, the settings and the history survive updates; the chosen profiles are in
`/Library/Application Support/fancurve/settings`.

To update, `git pull` and run `sudo ./install.sh` again.

Use one way or the other, not both: the two services share the label `dev.neednerd.fancurve`, and a second
`fancurve` refuses to start. With the `install.sh` service in place, Fan Monitor from the disk image shows *Installed
with install.sh* and leaves it alone; to let the app install its own, run `sudo ./uninstall.sh` first. The other
way round, `install.sh` refuses to replace a service installed by the app: remove it from the app's Settings first.

## Menu bar app

`app/` holds **Fan Monitor**, a small menu bar app (Swift, macOS 14 or later) that shows the chip temperature in the
menu bar: orange while `fancurve` spins the fans above Apple, red during max cooling. Its panel has four tabs:

- **Overview**: average and current temperature, where it sits on the curve, and each fan's min, current and max
  speed with who controls it; the profile for each power source, manual control with a timer, keeping the Mac
  awake while hot;
- **Sensors**: all the chip sensors, hottest first;
- **History**: temperature and fan speeds, from the last 10 minutes to the last 7 days;
- **Processes**: what uses the most power now, with Quit and Force Quit for your own processes, and over time.

It reads the fans and sensors straight from the SMC (no administrator rights needed) and `fancurve`'s state and
history from `/var/run/fancurve.json` and `/var/db/fancurve`. Changes go to `fancurve` through its socket, for
administrators only (see [PROTOCOL.md](PROTOCOL.md)). Without `fancurve` it still shows the fans and the sensors.

```sh
cd app
scripts/run.sh --open     # builds dist/Fan Monitor.app (without fancurve inside), signs it for this Mac and starts it
swift test                # unit tests
```

## Uninstall

A service installed from the app goes with **Remove** in the app's Settings (see Install). One installed with
`install.sh`:

```sh
sudo ./uninstall.sh
```

It stops the service, checks that the fans are back in automatic, puts back the energy mode if a profile had changed
it, and removes the programs, the service, the log rotation, the settings and the history. If the energy mode
cannot be put back it stops before removing anything: run it again. The logs stay in `/var/log/fancurve.log*`, and
the lock file `/var/run/fancurve.lock` stays too (removing it would let a second copy start next to one started by
hand).

## Manual control

```sh
cc -O2 -framework IOKit -o fans fans.c
./fans              # speed, target, limits and mode of each fan, and which SMC keys this Mac uses
sudo ./fans max     # all fans to maximum
sudo ./fans 3000    # all fans to 3000 rpm (kept between each fan's minimum and maximum)
sudo ./fans auto    # back to Apple's automatic control
```

While the service is running it takes the fans back within 5 seconds, so uninstall it before setting them by hand.

## Tips

- On AC power, `sudo pmset -c sleep 0` stops idle sleep during long builds, which is what triggers the DarkWake
  overheating. The display still turns off.
- High Power mode (`pmset powermode 2`) uses the fans for performance, not cooling: in tests the chip stayed
  around 102 °C even with the fans at maximum. With the High Power profile `fancurve` leaves the fans to Apple, so
  they are as loud as Apple wants them; set by hand with a curve profile, the curve's speeds still apply.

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
the socket: profiles, manual mode, max cooling, sleep and Power Nap, the history files, a restart. Then it runs
it against the SMC of other Macs: an M4 laptop that needs `Ftst` (and one whose `Ftst` won't go back to 0), a
one-fan M1, a MacBook Air without fans, a Mac without the mode key, one that refuses manual mode and one whose
sensors start answering 0. It needs no `sudo` and touches nothing outside a temporary
folder; time is virtual, so a run takes a couple of seconds.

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
| `app/scripts/` | `run.sh` (local build), `release.sh` (the signed disk image), `bundle.sh` (the version), `preview.sh` (renders) |
| `app/LaunchDaemons/` | the launchd service inside the released app, for `SMAppService` |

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
4. Publish `app/dist/release/Fan-Monitor-<version>.dmg`.

What the script does, in order:

1. Checks the signing identity and the notary profile, and stops with instructions if one is missing. It only takes a
   Developer ID Application identity of `TEAM_ID` (default `V82MZ523W9`) and refuses any other team's;
   `SIGN_IDENTITY` picks one when there are several, `NOTARY_PROFILE` names another profile.
2. Builds the app (release, arm64), runs `fancurve`'s unit tests and compiles it with `install.sh`'s flags plus
   `-arch arm64 -mmacosx-version-min=14.0`.
3. Puts `fancurve` in `Contents/MacOS` and `app/LaunchDaemons/dev.neednerd.fancurve.plist` in
   `Contents/Library/LaunchDaemons`, where `SMAppService` looks for it.
4. Signs `fancurve`, then the app around it, with the hardened runtime and a secure timestamp. No entitlements.
5. Sends the app to Apple's notary service (`notarytool submit --wait`) and staples the ticket to it.
6. Builds the disk image with `hdiutil` (the app and a link to /Applications) in a temporary folder, signs it,
   notarizes it and staples it, then asks `spctl` what Gatekeeper will say. Only then does it move the image to
   `dist/release/Fan-Monitor-<version>.dmg`: a file with that name is always signed and notarized.

`scripts/release.sh --adhoc` does the same with ad-hoc signatures and without Apple, to try the bundle and the disk
image on the Mac that built them; its image is `Fan-Monitor-<version>-adhoc-UNSIGNED.dmg`, never the release name. Gatekeeper rejects them anywhere else, and macOS registers a launch daemon only
from a notarized app (`SMAppService.h`), so **Install…** needs the real build.

Not on the Mac App Store: an App Store app must be sandboxed and may not ask for root (App Review Guideline 2.4.5),
and the sandbox refuses AppleSMC, so even a read-only edition would have no sensors and no fans to show.
