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
    sensors don't answer or give impossible values).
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

- A Mac with Apple Silicon and fans. Tested on a MacBook Pro 16" M5 Pro (Mac17,8) with macOS 26.5. Other Apple
  Silicon MacBook Pros, Mac mini and Mac Studio should work (same SMC keys), but they are untested. Intel Macs are
  not supported.
- The Xcode Command Line Tools, for the C compiler: `xcode-select --install`.
- Administrator rights: writing to the SMC needs root.

## Install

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
scripts/run.sh --open     # builds dist/Fan Monitor.app, signs it for this Mac and starts it
swift test                # unit tests
```

## Uninstall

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
./fans              # speed, target, maximum and mode of each fan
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
the socket: profiles, manual mode, max cooling, sleep and Power Nap, the history files, a restart. It needs no
`sudo` and touches nothing outside a temporary folder; time is virtual, so a run takes a couple of seconds.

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
