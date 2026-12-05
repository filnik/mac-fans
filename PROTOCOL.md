# fancurve ↔ Fan Monitor

How the root daemon `fancurve` and the menu bar app `Fan Monitor` talk to each other. The app never writes to the SMC
and never runs as root: it reads the files below and sends commands over the socket.

## Profiles

| id | Fans | Energy mode (`pmset powermode`) |
|----|------|---------------------------------|
| `low-power` | Apple's automatic | Low Power (1) for the power source it is assigned to |
| `apple` | Apple's automatic | left as it was before fancurve changed it |
| `high-power` | Apple's automatic | High Power (2) for the power source it is assigned to |
| `moderate` | our curve, today's values | left as it was |
| `aggressive` | our faster, louder curve | left as it was |

Curves (average temperature → rpm; `-1` = each fan's maximum):

| id | average over | thresholds °C | rpm per band | down |
|----|--------------|---------------|--------------|------|
| `moderate` | ~30 s (sample weight 1/6 every 5 s) | 68 75 82 88 94 | Apple 2500 3200 4000 4800 max | 3 min at least 4 °C below, 1 min when two levels or more below |
| `aggressive` | ~15 s (sample weight 1/3 every 5 s) | 62 68 74 80 86 | Apple 2800 3500 4300 5000 max | 3 min at least 4 °C below, 1 min when two levels or more below |

- Coming down: the hold starts when the average is at least 4 °C (`hysteresis`) below the current level's threshold.
  The fans come down after 180 s (`hold`), or after 60 s (`hold_far`) if at that moment the level the average calls
  for (with the same 4 °C margin) is at least two levels below the current one; they drop straight to that level.
  If the average rises again so that the drop is only one level, the 180 s apply, still counted from the same start.
  If it rises above threshold − 4 °C the hold is cancelled. Going up is immediate.

- `moderate` and `aggressive` keep every safety rule: never below Apple, max cooling (internally "emergency": ≥105 °C
  twice in a row, max until < 100 °C), max after 3 failed readings, fans back to Apple before sleep.
  - A reading fails when more than a quarter of the chip sensors do not answer or give 130 °C or more or a
    non-number, when fewer than a third give a value above 10 °C, or when the sensors that do are fewer than half of
    those of the first good reading after the daemon started (the sensors a Mac keeps switched off are always the
    same ones; the reference is not taken again at wake).
- The three Apple profiles do nothing to the fans while the Mac is fully awake: they stay with Apple, no max cooling
  of our own. During Power Nap they do not (see below).
- One profile for the power adapter (`ac`) and one for the battery (`battery`); the default is `moderate` for both,
  so the safety rules also hold on battery unless the user picks an Apple profile. The active one follows the
  current power source (IOPSGetProvidingPowerSourceType), checked every cycle.
- **Power Nap (DarkWake).** From the wake the daemon detects by the clocks until macOS announces the full wake, the
  status has `"dark": true` (also when an announced sleep is not seen within 60 s: in doubt, DarkWake) and:
  - the three Apple profiles run the `moderate` curve with all its safety rules (max cooling, failed readings →
    max). DarkWake is where macOS keeps the fans quiet under load. The status then shows what is running:
    `reason: "curve"` (or `sensors` / `emergency`), `curve` = the moderate curve, `level` and `target_rpm` from it,
    while `profile` stays the Apple one;
  - manual mode is suspended at any temperature and the profile runs instead (`manual.active` stays true,
    `reason` is not `manual`). It resumes at the full wake if its timer has not expired; a timer can expire while
    suspended. Max cooling during DarkWake does not end the suspended manual; if it is still on at the full wake,
    it does;
  - the keep-awake assertion is not taken.
  `dark` ends with the full wake, and also when a command that changes something is accepted (it comes from a
  person at the Mac, so a lost wake notification cannot leave manual suspended).
- Energy mode: when a source's profile is `low-power` or `high-power`, fancurve sets `pmset -c|-b powermode 1|2` for
  that source; before its first change it saves the mode it found for that source, and restores it when the source's
  profile becomes anything else. Verify with `pmset -g custom`; if `powermode` is refused, report an error in the
  status (do not fall back silently).
  - The mode found is written to the settings file (fsync of the file and its directory) before `pmset` changes
    it; if it cannot be saved, the mode is not changed (`cannot save settings`).
  - A source whose `powermode` line is missing from `pmset -g custom` has an unknown mode (-1), not 0: it is not
    changed, and the status reports `no powermode for ac|battery`.
  - All the `pmset` calls of one change share 5 s; one that has not finished by then is killed and the status
    reports `pmset timed out`.

## Manual mode

- Set by the app: one value for both fans, `percent` 0–100 of each fan's own range (min → max), and a duration in
  seconds (`0` = until the user switches back).
- While manual, the profile's automatic control is detached. Fans in manual at
  `min + percent / 100 × (max − min)`.
- Ends when: the user sends `auto`, the timer expires, the user picks a profile, or **max cooling** starts (if the
  timer expires in the same cycle, max cooling wins: `manual_off_max_cooling`, fans at max). In the
  last case the fans go to max, manual is turned off for good (event `manual_off_max_cooling`, the app shows a
  notification) and control continues with the active profile. With an Apple profile the fans stay at max until the
  reading is below 100 °C, then go back to Apple. The user can turn manual on again, but not while the chip is still
  in that condition (≥ 105 °C twice, not yet below 100 °C): `manual` is then refused with `error max-cooling`.
- 3 failed readings: max while they fail, then back to the manual value.
- Sleep: fans back to Apple before sleep as always; manual stays suspended during Power Nap (see Profiles) and
  resumes at the full wake if its timer has not expired.
- Not persisted: a daemon restart goes back to the profile.

## Fans on other Macs

The daemon finds out what the SMC of this Mac offers; it never writes a key it has not found with the expected type.

- **Fan count.** `FNum`, at most 4. On a Mac without fans (MacBook Air) the key does not exist: the daemon stays up
  with zero fans for the sensors, the history, the processes and the energy-mode profiles. No curve runs and nothing
  is written to the SMC: the status has `"fans": []`, `"curve": null`, `"reason": "apple"`, level 0, also with
  `moderate` or `aggressive`; there is no max cooling and `manual` is refused with `error no fans`. The app shows the
  temperature, the sensors, History and Processes, no fan rows, and the card "This Mac has no fans"; the manual
  slider is still there and answers "fancurve refused: no fans". Every minute the daemon looks for the fans again,
  in case the SMC was not ready at boot.
- **Mode key.** `F<n>md` (M5, Mac Studio M4) or `F<n>Md` (M1 to M4), probed once on fan 0. Values: 0 automatic,
  1 manual, 3 automatic held by macOS (`thermalmonitord`, M3 and M4 laptops). 0 and 3 both mean "with Apple".
  With neither key the daemon writes nothing: the fans stay with Apple and show `"error": true`.
- **Targets.** `F<n>Tg`, `F<n>Mn`, `F<n>Mx`, `F<n>Ac` are `flt` on every Apple Silicon Mac. The SMC does not enforce
  the limits, the daemon does. On `F<n>Md` Macs it writes the target only after the fan is in manual, and writes 0
  when it gives the fan back, so a target of ours is never taken for Apple's.
- **`Ftst` (M3 and M4 laptops).** There macOS holds the fans and refuses manual mode. When a fan refuses, and the key
  `Ftst` exists, the daemon writes `Ftst = 1` and tries again every second: macOS lets go after about 4 s. While
  `Ftst` is 1 every fan is ours ("never below Apple" cannot apply: Apple's target is gone), and none is left in
  automatic, where nobody would drive it. A fan whose target the SMC does not confirm gets its maximum written; if
  even that does not hold, it would sit in manual at an old target (often 0), so at the end of that cycle all the
  fans go back to Apple with `Ftst = 0`, in error, and the unlock is tried again. When the fans go back to Apple (Apple profile, level 0, sleep, stop, macOS not yielding)
  all of them return to automatic and `Ftst = 0` follows at once.
  - If `Ftst` does not go back to 0, macOS does not take the fans: the daemon puts them in manual at their maximum,
    with `"error": true`, and tries `Ftst = 0` again every cycle for as long as the fans are to be given back (one
    log line). Stopped in that state, it leaves them in manual at maximum and exits with an error, so launchd
    starts it again.
- **When macOS does not yield.** If a fan still refuses after 30 s (under heavy load macOS may not let go), or macOS
  takes back a fan we held more than 3 times in 5 minutes, the daemon gives every fan back, clears `Ftst` and leaves
  them to Apple for 10 minutes: it does not fight macOS. Meanwhile every fan has `"error": true` and `reason`,
  `level` and `target_rpm` keep saying what the profile asks for. An accepted command ends the wait at once.
  - During the 30 s a refused fan already has `"error": true`: at once on a Mac without `Ftst`, after 10 s where
    `Ftst` is being tried (a normal unlock takes about 4), and until the fan is really commanded.
  - Never at the top level (`level` 6: max cooling or failed sensors): there is no 10-minute pause, and one already
    running ends. After the 30 s the daemon gives the fans back, clears `Ftst` and starts again at the next cycle,
    for as long as the level lasts; without `Ftst` that is a new attempt every 5 s.

## Keep the Mac awake while hot

Setting `keep_awake`, on by default. On the power adapter, while the average is ≥ 68 °C, fancurve holds an
`IOPMAssertion` of type `PreventUserIdleSystemSleep` named "fancurve: chip is hot". It releases it when the average
stays below 64 °C for 3 minutes, when the Mac moves to battery, or when the setting is turned off. The display still
sleeps. Applies with every profile. It is released before the Mac sleeps and is not taken during a DarkWake (Power
Nap), only after a full wake: a Mac closed while hot must be able to go back to sleep.

## Socket `/var/run/fancurve.sock`

- Unix domain stream socket, mode 0666. The daemon checks the peer with `getpeereid`: only root or members of the
  `admin` group (gid 80, `mbr_check_membership`) may send commands that change something; anyone may `procs`.
- One request per connection: one line of ASCII, at most 256 bytes, ending in `\n`. One reply line, then close.
  Unknown or malformed requests: `error <reason>`. The daemon reads with a 2 s timeout and never blocks its control
  loop on a client.
- Error reasons: `malformed` (also: bytes after the newline, or closed before it), `too long`, `timeout`,
  `unknown command`, `unknown power source`, `unknown profile`, `bad value`, `permission denied`, `max-cooling`,
  `no fans`, `internal`. Parsing is strict: words separated by one space, no leading or trailing spaces, integers in plain
  decimal without sign or leading zeros.
- Commands:

| request | effect | reply |
|---------|--------|-------|
| `profile ac <id>` / `profile battery <id>` | sets that source's profile (saved), ends manual | `ok`, or `error cannot save settings` (nothing changes) |
| `manual <percent> <seconds>` | manual mode, percent integer 0–100, seconds 0–86400 | `ok`, or `error max-cooling` during max cooling, or `error no fans` on a Mac without fans |
| `auto` | ends manual, back to the active profile | `ok` |
| `keep-awake on` / `keep-awake off` | the setting (saved) | `ok`, or `error cannot save settings` (nothing changes) |
| `procs` | the processes now, as JSON (below), on one line | `{...}` |

- Changes are applied at the next cycle, which the daemon starts at once after a command, but never less than 1 s
  after the previous cycle (each cycle counts as one reading for the warm-up and for "105 °C twice"). The energy
  mode follows right after that cycle, and the status file is written again when it is done.
- The admin check is made only for commands that change something, and its answer (yes or no) is kept for 5
  minutes per uid, so a change of group membership is seen within 5 minutes.
- Accepted risks:
  - a local non-admin user can occupy the 8 connection slots (and the listen queue) and so delay or refuse the
    app's commands, for up to 2 s per connection; the control loop is not affected;
  - any process of an admin user can change the fans and `powermode` without a password. Max cooling still ends
    manual, so the fans cannot be held low past 105 °C.

`procs` reply:

```json
{"updated": 1796209975.7, "interval": 5.0, "total_watts": 26.4,
 "processes": [{"pid": 812, "uid": 501, "name": "java", "path": "/Library/Java/.../bin/java",
                "hint": "Gradle daemon", "watts": 9.6, "cpu": 612.0, "memory": 4187593113}]}
```

- Top 30 by `watts`, measured over the last sampling interval: energy from `proc_pid_rusage(RUSAGE_INFO_V6)`
  `ri_energy_nj` delta / interval; `cpu` = CPU time delta / interval × 100 (can exceed 100); `memory` =
  `ri_phys_footprint` bytes. Sampled every 5 s; before the second sample `updated` and `interval` are 0 and the
  list is empty. `total_watts` is the sum over all processes, not only the 30 listed. `name` and `path` are valid
  UTF-8 (other bytes become `?`).
- `name`: the kernel's process name, except for Claude Code installed by its own installer: its executable is
  `~/.local/share/claude/versions/<version>`, so the kernel calls it just "2.1.334" and the daemon names it
  "Claude Code 2.1.334". The same name goes into `procs-1m.ring`.
- `hint`: for `java` the known main classes (`GradleDaemon` → "Gradle daemon", `KotlinCompileDaemon` → "Kotlin
  daemon"), empty otherwise; the app adds its own descriptions for well-known system processes.
- The app may quit only processes whose `uid` is its own (with its own rights); others are "System process".

## Status file `/var/run/fancurve.json`

Version 2: everything from version 1 (see `FancurveStatus.swift`), plus:

```json
{"version": 2,
 "power_source": "ac",
 "profile": "moderate", "profile_ac": "moderate", "profile_battery": "apple",
 "energy_mode": {"ac": 0, "battery": 0, "error": null},
 "manual": {"active": false, "percent": 0, "until": null},
 "keep_awake": {"enabled": true, "active": false},
 "event": {"seq": 3, "type": "manual_off_max_cooling", "time": 1796209975.7}}
```

- `curve` is the active profile's curve, `null` for the three Apple profiles and on a Mac without fans. Its object
  gains `"hold_far": 60` next to `"hold": 180`.
- `fans`: one object per fan, none on a Mac without fans. `error` is true when the daemon could not command that
  fan: a failed write, or macOS not yielding it (see Fans on other Macs).
- `down_hold` (new, next to `down_in` and `down_to_rpm`): the hold in seconds that applies now to the pending drop,
  180 or 60; `null` when nothing is pending. `down_in` and `down_to_rpm` follow the same hold.
- `reason`, `level`, `curve_level`, `target_rpm` by state:

| state | `reason` | `level` | `curve_level` | `target_rpm` |
|-------|----------|---------|---------------|--------------|
| curve profile | `curve` | the curve's level | the same | the level's rpm (0 Apple, -1 max) |
| manual | `manual` | the curve's level as computed, for information (0 with an Apple profile) | the same | fan 0's manual rpm |
| Apple profile | `apple` | 0 | 0 | 0; `curve`, `down_in`, `down_to_rpm`, `down_hold` are `null` |
| failed sensors (curve profile or manual) | `sensors` | one past the top (6) | as computed | -1 |
| max cooling | `emergency` (the v1 name; only the UI says "Max cooling") | one past the top (6) | as computed | -1 |

- `energy_mode.ac` / `.battery`: the `powermode` read from `pmset -g custom` (0, 1, 2; -1 = that power source is not
  there, has no `powermode` line or could not be read), read again every minute. `energy_mode.error`: `null`, or a short English string:
  `powermode <n> not in effect on ac|battery` (pmset refused it, or something else changed it back),
  `no powermode for ac|battery`, `pmset -g custom failed`, `pmset timed out`, `cannot save settings`.
- `dark` (new, boolean): Power Nap, see Profiles. The table above describes the fully awake Mac; while `dark` is
  true the Apple-profile and manual rows do not apply.
- `manual.until`: Unix time when the timer ends, `null` = until switched back.
- `event`: the last event; `seq` increases by one per event (0 = none yet: then `type` is `""` and `time` 0). The
  app notifies once per new `seq` of type `manual_off_max_cooling`. Other types: `profile`, `manual_on`,
  `manual_off`, `max_cooling_on`, `max_cooling_off`, `sleep`, `wake`.
  - Order: every event is written to `events.ring` before the status file that shows it. When `seq` jumps by more
    than one, the missing events are in the ring.
  - `seq` continues across restarts: at start it resumes from the largest `seq` in `events.ring`, and the status
    shows that event again. It restarts from 0 only when the ring is missing or invalid.
  - `profile` is raised when the active profile changes, by a command or because the power source changed (arg =
    the new profile); not when the other source's profile is set.
  - `max_cooling_on` / `max_cooling_off` are raised only with a curve profile or from manual; the Apple profiles
    have no max cooling of their own. When max cooling ends manual, `max_cooling_on` comes first and
    `manual_off_max_cooling` right after, in the same cycle.

## History `/var/db/fancurve/` (root, readable by everyone)

Fixed-size ring files, so they never grow: written in place, one record at a time.

Common header, 32 bytes, little endian: `char magic[4]`, `uint32 version` (1), `uint32 record_size`,
`uint32 capacity`, `uint32 next` (index the next record goes to), `uint32 count` (records written, at most
capacity), 8 bytes reserved. Records follow, `capacity × record_size` bytes. A reader orders them by time and skips
records with `time == 0` or times out of order (a record caught mid-write).

- `temps-5s.ring`, magic `FT5S`, 720 records (1 h at one per cycle, 5 s) and `temps-1m.ring`, magic `FT1M`,
  10,080 records (7 days, one per minute). Record, 48 bytes:
  `double time` (Unix, end of the interval), `float avg`, `float reading_min`, `float reading_max`,
  `float rpm[2]` (mean actual rpm of fans 0 and 1), `float target_rpm` (-1 max, 0 Apple), `uint8 level`,
  `uint8 profile` (index in the profile table above), `uint8 flags` (bit 0 manual, bit 1 max cooling, bit 2
  keep-awake active, bit 3 sensors failed), 13 bytes reserved.
  Sleep shows as a gap: no records.
  - `level` is the status `level` (6 = max for safety); `target_rpm` in manual is fan 0's manual rpm.
  - A 5 s record covers the cycles of that interval (one, or five while warming up); a 1 min record covers the
    minute: `avg` and `rpm` are means, `reading_min`/`reading_max` the extremes, `target_rpm`, `level` and `profile`
    the last ones, `flags` the union. While warming up `avg` is the mean of the readings so far.
  - With no valid reading in the interval `reading_min` and `reading_max` are 0 (bit 3 is set); `avg` is 0 only if
    there has never been one; an unreadable fan gives rpm 0, and so does a fan the Mac does not have.
- `events.ring`, magic `FTEV`, 4,096 records of 16 bytes: `double time`, `uint32 seq`, `uint16 type`
  (0 profile, 1 manual_on, 2 manual_off, 3 manual_off_max_cooling, 4 max_cooling_on, 5 max_cooling_off, 6 sleep,
  7 wake), `uint16 arg` (profile index for 0, percent for 1).
- `procs-1m.ring`, magic `FTP1`, 10,080 records, one per minute. Record, 400 bytes: `double time`,
  `float other_watts` (everything outside the top 8), `float total_watts`, then 8 entries of 48 bytes:
  `char name[32]` (NUL-terminated: process name, plus " (hint)" when there is one; short-lived processes with the
  same name are summed), `float watts` (mean over the minute), `float cpu`, `float memory_mb`, `uint16 count`
  (distinct pids in the minute), `uint16 reserved`. Unused entries have `name[0] == 0`. Names are printable ASCII
  (other bytes become `?`), at most 31 characters; `cpu` and `memory_mb` (MiB) are means over the minute.

Sizes: about 35 KB + 480 KB + 64 KB + 4 MB, fixed.

## Settings `/Library/Application Support/fancurve/settings`

Root-owned, `key=value` lines, rewritten atomically: `profile_ac`, `profile_battery`, `keep_awake` (`1`/`0`),
`saved_powermode_ac`, `saved_powermode_battery` (`-1` = nothing saved). Missing or invalid file: defaults; a
missing or invalid line: that key's default.
