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

`fancurve` also keeps its current state in `/var/run/fancurve.json`, a single ~1 KB file replaced at every cycle,
for the menu bar app.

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
`updates`, `daemon`, `memguard` and `launch`. Names, paths and macOS's messages show as `<private>`; the call apps'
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
| The first read after a restart (E02) | `fancurve.log` | `power mode (ac) at start: macOS has powermode N: <what and why>` |
| The first step and keep-awake waits (7 Dec) | `fancurve.log` | `a reading of N °C (<sensor>) took the average to N °C, the next one back to N °C (first threshold N °C): fans not started`; `chip hot: keeping the Mac awake (average N °C, 68 °C or more for 30 s)`, never within 30 s of the average reaching 68 °C |
| Microphone and Core Audio (S02) | `audio` | `Core Audio read failed: <what>, OSStatus N`, `microphone reading unknown (was …)`, `microphone reading known again: … after N s unknown` |
| Calls | `calls` | `microphone in use: Zoom (us.zoom)`, `microphone free: …`, `call: Zoom is using the microphone: asking whether to quiet the fans` or `…: nothing to do, <why>`, `answer: Not Now…`, `quiet asked for 150 s: <why>`, `quiet renewed for 150 s` (info level, once a minute), `quiet ended: <why>`, `question withdrawn: <why>`, `call over: …` |
| Service install and updates (S01) | `service` | `register ok: status enabled` or `register failed: SMAppService N, status …` (right after an unregister macOS may refuse for a few seconds: the app retries), `fans back to macOS: confirmed (modes 0 0, no Ftst on this Mac)`, `automatic service update waits: <why>` (a call, quiet, manual mode, or `the fans are above Apple's speed or the chip is hot, up to 15 min (level N, average N °C)`), `automatic service update: begins`, `automatic service update: registered again`, `automatic service update skipped: <why>` |
| Sparkle | `updates` | `check started …`, `update found: build N`, `installing build N`, `download of build N failed: …`; for an automatic update, `build N downloaded: installs at a quiet moment, or on quit`, `downloaded update waits: <why>` (the panel is open, `the panel closed less than 2 min ago`, a call, quiet, manual mode, `Automatic updates is off`, or the heat, up to 15 min), `downloaded update installs now`, `installing downloaded build N at a quiet moment` |
| Commands to fancurve | `daemon` | `<command>: late reply…` or `…not delivered…`, then a count every 10 minutes and `fancurve answers again after N timeouts…`; `<command> failed: refused (<code>)`, `…a reply that could not be read` or `…nobody listening on the socket`, then a count every 10 minutes and `commands go through again after N failures…` |
