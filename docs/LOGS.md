# Reading the logs

What the fan service and the app write, where, and how big it can grow. Back to the [documentation](README.md).

## fancurve

`fancurve` writes `/var/log/fancurve.log` (readable without `sudo`), a line per change and a summary every 5 minutes:

```sh
tail -n 50 /var/log/fancurve.log
grep -E 'System Capabilities|Power Nap rules' /var/log/fancurve.log
```

A start and the first minutes of work look like this:

```
02/12 14:03:11 fancurve 0.1.4 (build 5)
02/12 14:03:11 start: 2 fans, 138 chip sensors
02/12 14:03:11 SMC: mode in F0md (now 0), without Ftst: direct manual; live sensors 137 of 138 (off 1, faulty 0)
02/12 14:03:11 profile moderate (charger)
02/12 14:03:12 average pending, reading 52.4 °C (TVD0) -> automatic, rpm 0/0
02/12 14:03:16 average 52.1 °C, reading 51.9 °C (TCMb) -> automatic, rpm 0/0
02/12 14:20:41 average 71.3 °C, reading 74.0 °C (TCMb) -> 2500 rpm, rpm 0/0 (written)
```

`average` is the smoothed temperature, `reading` the current reading and its sensor, and the last `rpm` pair the
actual fan speeds at that moment: `(written)` marks a cycle that changed the fans, which need a few seconds to get
there. The `SMC: …` line says what `fancurve` found in this Mac's SMC.

Right after it, one line per fan gives its limits as the SMC reports them and the speeds its curve levels run at on
them, the lowest and the highest of both profiles (9 Dec; see [each fan's speeds](guide/fans.md#each-fans-speeds)).
On a 16-inch MacBook Pro with M1 Pro, whose fans differ, the cycle lines then give one target per fan, fan 0's
first, where the fans' speeds for that level differ:

```
09/12 16:20:03 fan 0: 1499 to 4296 rpm: its curve levels run from 2500 to 4148 rpm
09/12 16:20:03 fan 1: 1499 to 4744 rpm: its curve levels run from 2500 to 4522 rpm
09/12 16:31:40 average 71.3 °C, reading 74.0 °C (TCMb) -> 3500 rpm, rpm 2800/2800 (written)
09/12 16:33:15 average 80.4 °C, reading 83.0 °C (TCMb) -> 4031/4522 rpm, rpm 3765/4300 (written)
```

- Where the fans run a level at the same speed, the target stays one number (`-> 3500 rpm` above; every level on
  fans that reach 5,777 rpm).
- A fan whose good limits change, or can be read only later, gets a new line within a minute. `fancurve` keeps only
  plausible limits (a maximum from 1,000 to 20,000 rpm, above a minimum above 0): `limits 1499 to 65535 rpm look
  wrong: it keeps 1499 to 4744 rpm, the last good ones`, or `limits not readable: it keeps …, the last good ones` when
  the read fails. These are said the first time, then at most once an hour, also when one wrong value follows
  another, with the changes in between counted, `(4 more times in the last 60 min)`; the good limits after them get
  one line (10 Dec; it used to be a line at every change). A fan that never had good ones is not driven, not even at
  **Max cooling**: it stays with Apple, its row says **limits look wrong**. `limits 1499 to nan rpm look wrong:
  fancurve does not drive it until they are right`, `limits not readable: fancurve does not drive it until they
  are`. Its target in the cycle line is `-`: `-> 3765/- rpm`.
- On a MacBook Pro with M3 or M4 (`Ftst`) such a fan keeps all the fans with Apple, Max cooling included, since
  `fancurve` drives all of them there or none (10 Dec; before, the fans went back and forth between macOS and
  `fancurve` every few seconds). They are taken as usual once the limits read right:

  ```
  10/12 09:20:28 fans stay with Apple: fan 1 has no plausible limits, and with Ftst fancurve drives all of them or none
  10/12 09:21:40 average 82.1 °C, reading 83.0 °C (Te05) -> 4000/- rpm, rpm 0/0 (a fan has no plausible limits: with Ftst they all stay with Apple)
  10/12 09:35:02 every fan has plausible limits now: fancurve drives the fans
  ```

The other lines say what happened and why:

```
07/12 09:17:03 behind the heat: java (Gradle daemon), pid 4242, 812 % CPU: the fans hold while it is at work
07/12 09:17:39 behind the heat: java (Gradle daemon), pid 4242, is done (3 % CPU): the fans no longer wait for it
07/12 09:19:46 chip hot: keeping the Mac awake (average 80.0 °C, 68 °C or more for 30 s)
07/12 09:28:33 no longer keeping the Mac awake (average under 64 °C for 180 s)
07/12 11:21:12 power source: charger -> battery, profile aggressive as before
07/12 11:23:42 a reading of 86.1 °C (TVD0) took the average to 63.5 °C, the next one back to 61.6 °C (first threshold 62 °C): fans not started
07/12 11:27:45 stopping: signal 15
07/12 11:27:45 stopped: fans on automatic
```

- `behind the heat` names the process the fans wait for on the way down ([the curve](guide/fans.md#going-up-and-coming-down)):
  when it is chosen or changes, when it is done or has exited, and `nobody to name any more` after a burst. The
  CPU is that of all the processes with its name, in percent of a core. These lines stay on your Mac: a problem
  report leaves them out.
- `fans not started` is a single hot reading: the first step out of Apple's control needs two in a row. At most
  one such line every 10 minutes, with the count of the others.
- `stopping: signal N` says who stopped the service: 15 is macOS or an update, 2 and 18 are Ctrl-C and Ctrl-Z on a
  copy started by hand.

A fan that `fancurve` holds in manual but that does not turn (9 Dec; see
[PROTOCOL.md](../PROTOCOL.md#a-fan-that-does-not-turn)):

```
09/12 12:48:14 fan 0 is not turning: 0 rpm for 10 s in manual at 4296 rpm: its target goes to its maximum, 4296 rpm, until it turns
09/12 12:48:19 fan 0 turns again: 4343 rpm after 15 s
09/12 13:02:40 fan 1 was not turning for 15 s when fancurve let go of it: now on automatic
09/12 13:05:42 fan 0 was not turning for 10 s, then 42 s went by without a reading: counted again from now
```

- `is not turning` comes after 10 s under 100 rpm with the fan in manual at a target of at least its minimum. From the
  next cycle the fan runs at its maximum until it turns.
- The run ends with `turns again`, at 100 rpm or more, or with `when fancurve let go of it` when the fan went back to
  Apple first (quiet, the Apple profile, a failed write), also outside a cycle: before sleep or a stop that line
  comes first, then `the Mac is going to sleep: fans to Apple` or `stopping: signal N`.
- `went by without a reading` ends a run after more than 30 s without a cycle and without a hand-back (a Power Nap that
  went back to sleep unannounced): the time it was seen not turning, then the gap. The count starts again from there.
- One such pair per fan every 10 minutes at most. The next `is not turning` line ends with `(N more times in the last
  M min)`, and the status shows every run.

During a call with Quiet Fans the energy mode goes no higher than Automatic, and to Low Power once the chip gets hot
(8 Dec; see [PROTOCOL.md](../PROTOCOL.md#quiet-during-calls)):

```
08/12 10:01:12 quiet for a call: fans to Apple and power mode no higher than Automatic, for 150 s unless the app renews it
08/12 10:01:12 quiet: power mode (ac) from High Power to Automatic until quiet ends
08/12 10:01:12 power mode (ac): powermode 0, was 2
08/12 10:09:40 quiet: average 90.4 °C (90 °C or more): Low Power until quiet ends
08/12 10:09:40 quiet: power mode (ac) from Automatic to Low Power until quiet ends
08/12 10:09:41 power mode (ac): powermode 1, was 0
08/12 10:42:03 quiet ended: everything goes back as it was
08/12 10:42:03 quiet: power mode (ac) back to High Power, the mode before quiet
08/12 10:42:04 power mode (ac): powermode 2, was 1
```

- The Low Power step names what started it: `quiet: average N °C (90 °C or more)` or `quiet: reading N °C
  (<sensor>, 100 °C or more)`, once per call. A call that found Low Power keeps it and logs no change.
- `back to <mode>, the mode before quiet` puts back the mode found at the start; `…, the choice made meanwhile` the
  one chosen in Fan Monitor during the call. A source changed in System Settings during the call is left alone and
  says `changed outside fancurve to powermode N: left as it is` instead, within a few seconds of the change.
- `power mode: macOS does not announce its changes (error N): read once a minute` (28 Dec) says that `fancurve` can't
  be told when the energy mode changes. It still finds the change by itself, up to a minute later.
- On a Mac without High Power (9 Dec), whose `pmset` has only `lowpowermode`, the first read says so once per power
  source: `power mode (ac): this Mac has no High Power: lowpowermode, Automatic or Low Power`. The lines above keep
  the same numbers there (`powermode 1` is Low Power, written as `lowpowermode 1`). A High Power in the settings stays
  there and counts as Automatic on such a Mac: the first read says `…: powermode 2 (High Power) is not on this Mac:
  Automatic in its place, in effect` (or `…: writing Automatic in its place`), and one that was waiting to be applied
  says `power mode: no high power on ac`.

`fancurve` also keeps its current state in `/var/run/fancurve.json`, a single ~1 KB file replaced at every cycle,
for the menu bar app.

### History files

- `history power-1m.ring: open failed (Permission denied), retrying every minute` reports a failure opening,
  validating or replacing the ring. The reason is the system error.
- `history power-1m.ring: write failed (No space left on device), retrying every minute` reports a write failure.
- `history power-1m.ring: back to normal` reports that a later append succeeded.
- `history power-1m.ring: wall clock moved backwards, restarting minute sampling` reports one reset of the
  pending minute. The daemon keeps the records already written and resumes sampling against the current clock.

**Report a Problem** recognizes these formats. Power readings stay in the local ring.

### Sleep and DarkWake

- `the Mac is going to sleep: fans to Apple` reports a handback. It can come from the usual sleep warning
  or from powerd reporting CPU power loss during DarkWake. Two warnings for one transition give one line.
- `CPU back after N s: resuming (video on|off)` reports a return from a CPU-loss warning. The daemon
  uses the measured sleep gap, rounded to seconds, or 0 if no sleep was observed. Video off means DarkWake.
- `PreventSystemSleep on AC: resuming in DarkWake after 10 s (System Capabilities 9)` means the CPU stayed
  awake, video went off and an assertion was still in force at the check. The elapsed time can vary by a cycle.
  Without confirmation, `the announced sleep did not arrive` still marks the 60 s fallback.
- `an unannounced sleep of 110 s: restarting fan control` means the clocks found a sleep with no prior handback.
  The daemon starts a fresh average. It keeps the fans at maximum for **Max cooling** or unreadable sensors.
  Otherwise it hands them back to Apple first. ` (handback failed)` means it could not confirm automatic
  control for every fan. Check the surrounding fan and `Ftst` lines.
- `IOPMConnection … failed: relying on legacy sleep notifications and clocks` appears once per daemon run
  for the first failure. A missed DarkWake delivery skips early resume for that transition. A lookup,
  creation, registration or acknowledgement failure disables early resume until the daemon restarts.
  The public listener alone can miss sleep from DarkWake.

**Report a Problem** recognizes these messages and can include them in the diagnostic report.

### Closed-lid safeguards

- `lid awake: assertion held` and `assertion released` mark the life of the closed-lid assertion.
- `lid awake: closed-lid cooling on` marks the effective cooling profile and suspended manual or quiet control.
  `maximum (closed lid)` on a temperature line is the maximum that either closed-lid safeguard asked for.
- `lid awake: L1 (average)`, `L2 (lease_expired)` and `L3 (battery)` identify each intervention and its reason.
  `L1 (spike)` comes at the first reading of 100 °C, `L2 (spike)` only with two in a row.
  `lid awake: L1: Low Power in effect` starts the minute that Low Power has before heat can lead to sleep.
  `Low Power was already on` and `Low Power not in effect` (refused, timed out or turned off since) say that there is
  nothing to wait for: if the heat was at the level of sleep, `L2` follows within one cycle. When the energy modes
  can't be read there is no line of these three: `L2` follows 10 seconds after `L1` if the heat was at that level.
  `lid awake: L1: temperatures back to normal` says that the temperatures have been normal for a minute: from there
  L1's count of hot time goes back, and the Mac stays awake.
  `lid awake: L1 over: cool, with an external display` comes only with an external display connected: the previous
  energy mode is given back with the lid closed, and later heat starts again from `L1`. The first time it comes in place
  of the line before, after a minute; when the heat keeps coming back it comes later each time, up to an hour, and that
  line is there too.
  `lid awake: sleep asked` gives the result of the request. `sleep asked (Dark Wake Thermal Emergency)` is a request
  that macOS honors even while another app prevents sleep: the ladder uses it from the second request when the Mac is
  hot. When macOS refuses that reason, a second line without it gives the result of the plain request made right after.
  `accepted` means that macOS took the request, not that the Mac slept: a plain one can still be dropped.
- `L3 runs /sbin/shutdown -h now (battery)` marks the shutdown request. A failed record, settings write or
  shutdown helper has its own line. Retries run at least 30 seconds apart while L3 holds. Repeated lines for
  attempts, spawn errors and failed exits are summarized at most once an hour. The shutdown request record is described in
  [the protocol](../PROTOCOL.md#awake-with-the-lid-closed).
- `lid guard: asking (average)` marks the start of the 20-second answer window for Low Power. The daemon
  logs the question even without the app or notification permission. `lid guard: Keep Awake selected` marks
  an accepted hold. Fixed battery limits still apply.
- `lid guard: Low Power requested (battery)`, `sleep requested (answer)` and `shutdown requested (battery_rising)`
  give the action and its reason. `lid guard: sleep asked (Dark Wake Thermal Emergency)` gives the result of each
  attempt. The guard shares
  the L3 helper and its hourly log limit with the ladder.
- `lid guard: power mode (ac) back to Automatic` marks restoration of the saved mode. `lid guard: closed-lid
  cooling on` and `off` show when the guard takes and releases fan control. These lines contain no peer identity.
  The dev daemon logs `dev: lid guard: Low Power (logged only)` and makes the verified sleep requests.
- `lid guard: stopped asking for sleep after temperatures returned to normal` marks the end of retries after
  one minute at normal temperatures. Cooling then follows the state the guard returns to.

### How big the logs get

- **Installed from the disk image.** There is no `newsyslog` rule: the log grows by a few tens of KB a day, and
  `fancurve` itself starts a new file at 50 MB (the old one becomes `fancurve.log.old`, replacing the one before).
  `/var/log/fancurve.err`, where only a crash writes, gets the same at 1 MB when `fancurve` starts
  (`fancurve.err.old`). A file that cannot be renamed is emptied instead, so the logs never take more than about
  100 MB and 2 MB. Either way the log says so, with the size before and, for an emptied file, the error.
- **Installed from source.** macOS's `newsyslog` starts a new log file every day, or sooner past 10 MB, and keeps
  the last three weeks, compressed (`/var/log/fancurve.log.0.bz2` … `.20.bz2`); `/var/log/fancurve.err` starts a
  new one past 1 MB and keeps five. `fancurve`'s own limits (50 MB and 1 MB) stay behind them.

Removing the service, from the app or with `uninstall.sh`, leaves the logs in `/var/log/fancurve.log*`.

## Fan Monitor

Fan Monitor writes to the unified log, under its bundle id, in the categories `audio`, `calls`, `service`,
`updates`, `daemon`, `memguard`, `awake`, `charger` and `launch`. Names, paths and macOS's messages show as `<private>`; the call apps'
names and bundle ids come from the app's own list and show as they are. Nothing of what the microphone hears is
logged: the app never opens it.

```sh
/usr/bin/log show --last 1d --predicate 'subsystem == "dev.neednerd.fanmonitor" AND process == "FanMonitor"' --info
/usr/bin/log stream --predicate 'subsystem == "dev.neednerd.fanmonitor" AND process == "FanMonitor"' --info
```

The full path matters in zsh, the default shell, where `log` is a built-in command. The process filter leaves out
the tests and the soak runner, which log under the same subsystem.

The runaway-process guard keeps its own file, `~/Library/Logs/FanMonitor/guard.log`: see
[Runaway processes](guide/behaviours.md#runaway-processes).

## The lines that decide the checks still open on a real Mac

| Check | Where | Line |
|---|---|---|
| DarkWake detection (T01) | `fancurve.log` | `start: System Capabilities …`, `woke after … (System Capabilities …)`, `full wake: System Capabilities … at the notification`, then `System Capabilities 15, graphics on, N s after the full-wake notification` or `System Capabilities still …` |
| Log caps | `fancurve.log`, `fancurve.err` | `fancurve.log was N bytes: it is now fancurve.log.old…` or `…could not become fancurve.log.old (<error>): emptied`; the same with `fancurve.err` |
| A pmset write that timed out (E01) | `fancurve.log` | `power mode (ac): pmset timed out writing powermode N (attempt 1)…`, then `…in effect after N attempts (M timed out)…` or `…stopped writing powermode N…: <why>` |
| The first read after a restart (E02) | `fancurve.log` | `power mode (ac) at start: macOS has powermode N: <what and why>`; during a call `…: a call is on: Automatic until it ends` or `…: Low Power until it ends` (`…: a call is on: Low Power, the choice made in the app, until it ends` when that Low Power was the user's choice, not yet confirmed at the stop); after a crash in quiet's Low Power, `…: macOS has powermode 1: putting back powermode 2, saved before a call`, never `adopted as the choice` |
| Energy mode in quiet (8 Dec) | `fancurve.log` | `quiet: power mode (ac) from High Power to Automatic until quiet ends`; `quiet: average N °C (90 °C or more): Low Power until quiet ends` or `quiet: reading N °C (<sensor>, 100 °C or more): …`, then `quiet: power mode (ac) from Automatic to Low Power until quiet ends` (`quiet: power mode (ac) from Automatic to Low Power, the choice made in the app` when the Low Power is the user's own choice made in the app); at the end `quiet: power mode (ac) back to High Power, the mode before quiet` or `…, the choice made meanwhile` |
| Each fan's speeds (9 Dec) | `fancurve.log` | `fan N: Mn to Mx rpm: its curve levels run from A to B rpm`, once per fan at start and when its limits change, then cycle targets `-> A/B rpm` (one number where the fans' speeds are the same) that match [the table](guide/fans.md#each-fans-speeds) for the fans' maximum; never `look wrong` or `not readable` on a Mac whose SMC answers, never a `-` target |
| A fan that does not turn (9 Dec) | `fancurve.log` | `fan N is not turning: R rpm for N s in manual at N rpm: its target goes to its maximum, N rpm, until it turns`, then `fan N turns again: N rpm after N s`, `fan N was not turning for N s when fancurve let go of it: now …` (before `the Mac is going to sleep` at a sleep) or `fan N was not turning for N s, then N s went by without a reading: counted again from now`; never with a fan that turns, and not for a start from a long stop |
| The first step and keep-awake waits (7 Dec) | `fancurve.log` | `a reading of N °C (<sensor>) took the average to N °C, the next one back to N °C (first threshold N °C): fans not started`; `chip hot: keeping the Mac awake (average N °C, 68 °C or more for 30 s)`, never within 30 s of the average reaching 68 °C |
| Microphone and Core Audio (S02) | `audio` | `Core Audio read failed: <what>, OSStatus N`, `microphone reading unknown (was …)`, `microphone reading known again: … after N s unknown` |
| Calls | `calls` | `microphone in use: Zoom (us.zoom)`, `microphone free: …`, `call: Zoom is using the microphone: asking whether to quiet the fans` or `…: nothing to do, <why>`, `answer: Not Now…`, `quiet asked for 150 s: <why>` (`Quiet Fans answered`, `During calls is Always`, `Stay Quiet answered, until turned off`, `the app started again, the quiet held until turned off is still on` (a relaunch that found it still on in `fancurve`), `Quiet Fans turned on, until the call ends` or `Quiet Fans turned on, until turned off`), `quiet renewed for 150 s` (info level, once a minute), `call seems over: the microphone has been free for 15 s: asking whether to stay quiet, back to normal in 10 s without an answer`, `quiet lease shortened to 30 s while the question is open` (the question takes a 30 s lease; the next `quiet renewed for 150 s` or `quiet asked for 150 s: Stay Quiet answered…` restores the normal one), `no notification: the panel is open, its card asks` (or `…: a Focus is on, the menu bar badge and the panel ask`), `quiet ended: <why>` (`Back to Normal answered`, `no answer in 10 s`, `Quiet Fans turned off`, `End Now`, `the microphone has been free for 15 s`, or with the microphone free for 15 s and nothing left to ask about: `… and the lease ran out` (a sleep outlasted it), `… and the fan service is gone`, `… and the fan service no longer reports quiet` (fancurve dropped the quiet, after a restart for one)), `question withdrawn: <why>` (`no answer in 10 s`, `the microphone is in use again, the same call goes on`, or `a new call started as the question ran out, During calls is Always`), `call over: …` (before the lines of what the same step does next) |
| Service install and updates (S01) | `service` | `register ok: status enabled` or `register failed: SMAppService N, status …` (right after an unregister macOS may refuse for a few seconds: the app retries), `handback: back with macOS (modes 0 0, no Ftst on this Mac)` after Remove (within about 10 s when `fancurve`'s status isn't fresh: not running, or just woken), and after an Update or Repair that found `fancurve` running (who has the fans, as the app judges them: `back with macOS`, `NOT back: …` or `NOT confirmed`, also every fan on automatic with `Ftst not readable`; then each fan's raw mode: 0 automatic, 1 manual, 3 automatic with macOS holding it, -1 not readable; and `Ftst`), `automatic service update waits: <why>` (a call, `quiet is held until it is turned off (Stay Quiet or Quiet Fans)`, quiet, manual mode, or `the fans are above Apple's speed or the chip is hot, up to 15 min (level N, average N °C)`), `automatic service update: begins`, `automatic service update: registered again`, `automatic service update skipped: <why>` |
| A dead charger or macOS using the battery on purpose | `charger` | `using the battery: charge N%, W W in, not charging reason R` or `no power: charge N%, …`, once when the battery takes over from a charger that gives nothing (`R` is macOS's `ChargerData.NotChargingReason`; from 75% up the app can't tell the two apart), and `not enough for 2 minutes: notified` or `no power for 2 minutes: notified` |
| Open at login | `launch` | `open at login: on by default, registering`, then `open at login: register ok, on` or `open at login: register failed: SMAppService N, off` (the next launch tries again); `open at login: default already in place, on` (or `…, waiting for approval in Login Items`, or `…, opened as a login item` when macOS opened the app as a login item, maybe one added by hand); `open at login: default not applied yet, <why>` (`not the Developer ID app in Applications` or `not an app macOS can open at login`); from the switch, `open at login: register ok, …` or `open at login: unregister ok, off`; after **Remove**, `open at login: unregister after Remove ok, off`. A failure is `… failed: <domain> N, <state>`, and the switch shows the state macOS has. The default waits 8 s after launch, then while a step on the fan service is at work (up to 2 min). `reopen right after launch: panel not shown`: Fan Monitor was opened again in its first 10 s, as a second login item does |
| Sparkle | `updates` | `check started …`, `update found: build N`, `installing build N`, `download of build N failed: …`; for an automatic update, `build N downloaded: installs at a quiet moment, or on quit`, `downloaded update waits: <why>` (the panel is open, `the panel closed less than 2 min ago`, a call, quiet (also when held with Stay Quiet or Quiet Fans), manual mode, `Automatic updates is off`, or the heat, up to 15 min), `downloaded update installs now`, `installing downloaded build N at a quiet moment` |
| Commands to fancurve | `daemon` | `<command>: late reply…` or `…not delivered…`, then a count every 10 minutes and `fancurve answers again after N timeouts…`; `<command> failed: refused (<code>)`, `…a reply that could not be read` or `…nobody listening on the socket`, then a count every 10 minutes and `commands go through again after N failures…`; `command queue full (64 waiting, fancurve slow or gone): dropped the oldest, a <command>` (the app's queue of commands holds 64, the oldest goes first), then a count every 10 minutes and `fancurve takes commands again after N dropped from a full queue…` |
