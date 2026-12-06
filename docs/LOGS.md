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
02/12 14:03:11 start: 2 fans, 138 chip sensors
02/12 14:03:12 average pending, reading 52.4 °C (TVD0) -> automatic, rpm 0/0
02/12 14:03:16 average 52.1 °C, reading 51.9 °C (TCMb) -> automatic, rpm 0/0
02/12 14:20:41 average 71.3 °C, reading 74.0 °C (TCMb) -> 2500 rpm, rpm 2498/2502 (written)
```

`average` is the smoothed temperature, `reading` the current reading and its sensor, and the last `rpm` pair the
actual fan speeds. The second line of the log (`SMC: …`) says what `fancurve` found in this Mac's SMC.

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

Fan Monitor writes to the unified log, under its bundle id, in the categories `audio`, `service`, `updates`,
`daemon` and `memguard`. Names, paths and macOS's messages show as `<private>`:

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
| Microphone and Core Audio (S02) | `audio` | `Core Audio read failed: <what>, OSStatus N`, `microphone reading unknown (was …)`, `microphone reading known again: … after N s unknown` |
| Service install and updates (S01) | `service` | `register ok: status enabled` or `register failed: SMAppService N, status …`, `automatic service update waits: <why>`, `update: registered again` |
| Sparkle | `updates` | `check started …`, `update found: build N`, `installing build N`, `download of build N failed: …` |
| Commands to fancurve | `daemon` | `<command>: late reply…` or `…not delivered…`, then a count every 10 minutes and `fancurve answers again after N timeouts…` |
