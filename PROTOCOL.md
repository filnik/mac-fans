# fancurve ↔ Fan Monitor

How the root daemon `fancurve` and the menu bar app `Fan Monitor` talk to each other. The app never writes to the SMC
and never runs as root: it reads the files below and sends commands over the socket.

## Profiles

| ID | Fan control | History ID |
|----|-------------|------------|
| `apple` | Apple's automatic control | 1 |
| `moderate` | the standard curve | 3 |
| `aggressive` | the faster, louder curve | 4 |

Profiles affect fan control only. Historical IDs 0 and 2 also used Apple's fan control.

Curves (average temperature → rpm of a fan whose maximum is 5777 rpm, see Each fan's levels; `-1` = each fan's maximum):

| id | average over | thresholds °C | reference rpm per band | down |
|----|--------------|---------------|--------------|------|
| `moderate` | ~30 s (sample weight 1/6 every 5 s) | 68 75 82 88 94 | Apple 2500 3200 4000 4800 max | one level at a time, see below |
| `aggressive` | ~15 s (sample weight 1/3 every 5 s) | 62 68 74 80 86 | Apple 2800 3500 4300 5000 max | one level at a time, see below |

- **Each fan's levels** (since 9 Dec 2026; the levels used to be the same rpm on every fan, those of the 16" MacBook
  Pro M2 to M5 Pro/Max). The rpm in the table are a fan's whose maximum is 5777 rpm (`REF_MAX`). On each fan, with
  its limits `F<n>Mn`..`F<n>Mx` (`level_rpm` in fancurve.c, its twin `Curve.levelRpm` in the app):
  - **Mx of 5777 or more:** every level the same share of the fan's maximum, `round(rpm × Mx / 5777)`: louder on a
    faster fan, as the 16" is at the same share.
  - **Mx under 5777:** every level under the fan's maximum (rpm < Mx) keeps the table's rpm, as before 9 Dec: never
    slower than before. The table rises, so from the first level that is not under Mx, those levels and max are
    spread evenly over what is left above the last level kept, up to Mx, to the nearest rpm; max is Mx. If no level
    is under Mx, they are spread from `Mn`. On the 16" M1 Pro `aggressive`'s 4300 and 5000 were both fan 0's
    maximum: now it has five speeds there.
  - Never under `Mn`, never over `Mx`. Apple (0) and max (-1) keep their meaning. Two fans of the same Mac can get
    different rpm for the same level:

  | fan maximum | `moderate` levels 1 to 4 | `aggressive` levels 1 to 4 |
  |-------------|--------------------------|----------------------------|
  | 5777 (16" M2 to M5 Pro/Max) | 2500 3200 4000 4800 | 2800 3500 4300 5000 |
  | 5349 | 2500 3200 4000 4800 | 2800 3500 4300 5000 |
  | 4900 (Mac mini) | 2500 3200 4000 4800 | 2800 3500 4300 4600 |
  | 4744 (16" M1 Pro, fan 1) | 2500 3200 4000 4372 | 2800 3500 4300 4522 |
  | 4296 (16" M1 Pro, fan 0) | 2500 3200 4000 4148 | 2800 3500 3765 4031 |
  | 2500, minimum 1499 | 1699 1899 2100 2300 | 1699 1899 2100 2300 |
  | 7826 | 3387 4335 5419 6502 | 3793 4741 5825 6773 |

  (The rule of the morning of 9 Dec 2026, the same share on every fan, made the M1 Pro slower at every level:
  `aggressive`'s 2800 was 2082 there.)
  - **Only plausible limits are kept** (`fan_limits_plausible` in smc.h): a minimum above 0 and a maximum above it,
    from 1000 to 20000 rpm. The daemon reads them in every cycle, as it always did for its targets. With limits that
    are not plausible (a maximum of 65535, 900, not a number) or a read that fails, the fan keeps the last good ones,
    for its levels, max cooling and manual alike; until 9 Dec any maximum above the minimum was taken, and a fan whose
    `F1Mx` read 65535 got 65535 at max cooling. A fan that never had plausible limits is not driven: it stays with
    Apple and shows `"error": true`, `null` in `rpm_fans` (as a fan whose limits cannot be read always was) and, since
    10 Dec 2026, `"no_limits": true`. Not even max cooling or failed readings take it, as there is no maximum to write
    (the one exception to them, see Profiles); on a Mac with `Ftst` no fan is taken while one has none (see Fans on
    other Macs). So every fan the daemon drives has limits for its levels; `level_rpm` keeps the table's rpm only for
    limits no driven fan has.
  - The log says each fan's limits and the range of its levels (the lowest and highest of both curves) at start and,
    checked every minute, whenever good limits change. Wrong or unreadable ones, also from one wrong value to another,
    are said the first time and then at most once an hour, with ` (N more times in the last M min)` for the changes
    not said; the good ones after them are said once (since 10 Dec 2026: a reading that changed every minute logged a
    line a minute):
    `fan 0: 1499 to 4296 rpm: its curve levels run from 2500 to 4148 rpm`,
    `fan 1: limits 1499 to 65535 rpm look wrong: it keeps 1499 to 4744 rpm, the last good ones`,
    `fan 1: limits 1499 to nan rpm look wrong: fancurve does not drive it until they are right` (never any good ones),
    `fan 1: limits not readable: it keeps 1499 to 4744 rpm, the last good ones`, and
    `fan 1: limits not readable: fancurve does not drive it until they are`.
  - The thresholds, averages, waits, hysteresis, max cooling and failed sensors do not change, and neither does
    manual mode (a percentage of each fan's range). The daemon picks levels by temperature, the same on every Mac;
    only the rpm it writes to each fan change.

- Going up is immediate, to the level the average calls for, except for the first step.
- **The first step needs two readings** (since 7 Dec). Leaving Apple's control, from level 0 to any level, needs
  the average to call for it on two readings in a row; the second one goes straight to the level it calls for. A
  short average follows one hot reading too closely: with `aggressive`, in 15 hours, 11 of 23 fan starts came from
  one or two hot readings (average 63.5 °C after a reading of 86.1 °C, the next one 57.7 °C), each with 100-170 s
  at 2800 rpm. It costs one reading (5 s), and only there:
  - from level 1 up, max cooling, failed sensors, the level a restart takes from its five readings and the one a
    profile change takes from the average react as before;
  - in Power Nap (`dark`) nothing waits: that is where macOS leaves the fans still;
  - a failed reading between the two does not start the count over.

  The status does not show the wait: `level` is 0 for one more reading. When the second reading does not call for
  it, the log says `a reading of 86.1 °C (TVD0) took the average to 63.5 °C, the next one back to 61.6 °C (first
  threshold 62 °C): fans not started`, at most once every 10 minutes, with the count of the others.
- Coming down is one level at a time, never a jump (it used to be one wait and then straight to the level asked
  for, from max to Apple in one step). A request to come down starts when the average is at least 4 °C
  (`hysteresis`) below the current level's threshold, and is cancelled if the average rises above threshold − 4 °C.
  A level is given up when the request has lasted the wait below **and** the reading of that cycle allows the lower
  level too: never below what the chip asks for right now. The wait depends on who made the heat:

  | `descent.reason` | when | first level | following levels | lowest speed → Apple |
  |------------------|------|-------------|------------------|----------------------|
  | `process_busy` | the responsible process is still at work | 180 s (`hold`) | 180 s each | 90 s (`hold_last`) |
  | `process_done` | it has stopped working, or exited | at once | 20 s each (`step`) | 90 s (`hold_last`) |
  | `chip_cool` (since 7 Dec) | it is still at work, but the chip has been cool for 60 s in a row | at once, or 30 s after a level just given up | 30 s each (`step_slow`) | 90 s (`hold_last`) |
  | `no_process` | nobody to name, and always in Power Nap | 180 s (`hold`), or 60 s (`hold_far`) when the average calls for two levels or more below | 30 s each (`step_slow`) while the same request lasts | 90 s (`hold_last`) |

  With `no_process` and `process_busy` the first level above the lowest speed is never given up earlier than before this change; only a
  responsible process that is done brings the fans down sooner, and the last hold is 90 s instead of 180.
- **A cool chip lets go of the hold** (`chip_cool`, since 7 Dec; a build whose heavy work was over had held the
  maximum on a chip at 54 °C, 3 minutes a level). "Cool" is an average low enough for Apple's level: more than 4 °C
  (`hysteresis`) under the first threshold, so below 64 °C with `moderate` and 58 °C with `aggressive`. Once it has
  been so for 60 s in a row during a request to come down, the fans come down as with nobody to name. An average
  back over that limit starts the minute again and the hold applies again from the level reached; over a threshold
  the fans go up at once. The log says `(the process behind the heat is still at work, but the chip is cool: coming
  down)` where it said `(… is still at work: holding)`.
- **The responsible process.** When the curve climbs, and at every 5 s sampling while the fans are up and nobody
  is named, the daemon looks for the process name using the most CPU, all the processes with that name together (a
  build is a swarm of short-lived compilers; the Gradle and Kotlin daemons are both `java`). It is named if that is
  at least 150 % of a core (`busy_cpu`: from a week of history, the busiest name of an idle minute reaches it 2
  times in 100, at the top level it is over it 86 times in 100; one thread stuck at 100 % never qualifies).
  - It stays "at work" while the name uses at least 120 % of a core: under `busy_cpu`, for the lighter phases of a
    build, and over one core (it was 80 % until 7 Dec: one thread left at 100 % when the work was over held the fans
    for as long as it ran). It is "done" at once when no process has that name any more, or after two samplings in a
    row (10 s) under 120 % if one is still there. If it gets busy again (150 %) before the fans are back with Apple,
    the fans hold again.
  - A name seen at work for fewer than three samplings was a burst, not the cause: when it stops nobody is named.
  - A new climb with another name busier than 150 % names that one; with none, the one from before stays while it
    is still at work.
  - Nobody is named in Power Nap, with the fans at Apple's level, or before the second sampling.
  - The log names it on lines of its own, when it is chosen or changes and when it stops or resumes work:
    `behind the heat: java (Gradle daemon), pid 4242, 812 % CPU: the fans hold while it is at work`, then `… is
    done (3 % CPU): the fans no longer wait for it`, `… has exited: …` (also after `is done`), or `behind the heat: nobody to name any
    more: …` after a burst or a new climb with nobody busy enough. The name is written as in `procs-1m.ring`:
    printable ASCII, at most 31 characters. The cycle line keeps saying only that there is one (`(the process
    behind the heat is still at work: holding)`), and says `(… is done: coming down)` only while the average
    asks for a lower level. Like the rings, the `behind the heat` lines stay on the Mac: Report a Problem must
    not carry them.
  - Max cooling, failed sensors, quiet and manual do not look at any of this.

- `moderate` and `aggressive` keep every safety rule: never below Apple, max cooling (internally "emergency": ≥105 °C
  twice in a row, max until < 100 °C), max after 3 failed readings, fans back to Apple before sleep.
  - The one exception to max cooling and failed readings, with every profile: a fan whose limits never read plausible
    (see Each fan's levels) stays with Apple, as there is no maximum to write for it, and on a Mac with `Ftst` so do
    all its fans (see Fans on other Macs). macOS's own thermal control still runs them; the status shows them in error,
    that fan with `"no_limits": true`.
  - A reading fails when more than a quarter of the chip sensors do not answer or give 130 °C or more or a
    non-number, when fewer than a third give a value above 10 °C, or when the sensors that do are fewer than half of
    those of the first good reading after the daemon started (the sensors a Mac keeps switched off are always the
    same ones; the reference is not taken again at wake).
- The Apple profile leaves the fans to Apple while the Mac is fully awake, except for two safety rules that
  hold with every profile (since 5 Dec; the Apple profiles used to have none of their own): max cooling (≥ 105 °C
  twice in a row: max until < 100 °C) and max after 3 failed readings. The daemon then takes the fans (with the
  `Ftst` unlock where macOS holds them), `reason` is `emergency` / `sensors` while `profile` stays the Apple one,
  and when it is over the fans go back to Apple. On a Mac without fans there is nothing to take. During Power Nap
  the Apple profile runs a curve, and chosen with the fans up it first brings them down (both below).
- One profile for the power adapter (`ac`) and one for the battery (`battery`); the default is `moderate` for both,
  so the curve also runs on battery unless the user picks an Apple profile. The active one follows the
  current power source (IOPSGetProvidingPowerSourceType), checked every cycle; a source that cannot be read counts
  as the power adapter here. A change of source is logged with the profile it brings, also when that is the same
  one: `power source: charger -> battery, profile aggressive as before`, or `… profile moderate (was aggressive)`.
- **A change of profile comes down one level at a time too**, by a `profile` command or with the power source
  (since 7 Dec; the new curve's level used to apply at once: from 5000 rpm with `aggressive` to Apple in one step,
  on a chip at 58 °C that `moderate` leaves to Apple). When the curve is driving the fans, the new curve starts
  from its level at or just below the speed they are commanded at (the maximum stays the maximum, a speed under
  its lowest level starts there), or from the level the average calls for when that is higher: going up stays
  immediate. From there the fans come down by the rules above, as a new request. Levels do not match across
  curves, so the fans lose some speed at once and never gain any on any fan (whoever picks a quieter profile must
  not hear them get louder): on the table's rpm less than a level, from `aggressive` to `moderate` 5000 → 4800,
  4300 → 4000, 3500 → 3200, 2800 → 2500. Since 9 Dec 2026 the comparison is on each fan's own levels (see Each
  fan's levels), whose order can differ from the table's: the new level is the highest that is at or below the old
  speed on every fan the daemon drives (with no limits read yet, on the table's rpm), so where the fans' levels
  differ one fan can lose more than a level at once. On a 16" M1 Pro (fan 0, fan 1) `aggressive`'s 4031/4522 →
  4000/4000, 3765/4300 → 3200/3200 (`moderate`'s 4000 would be louder on fan 0, so fan 1 drops 1100 rpm),
  3500 → 3200, 2800 → 2500. When the curve is not driving the fans (manual, quiet, max cooling, failed sensors, fans macOS
  keeps or spins faster) the new curve starts from the level the average calls for, as it always did.
  - **To the Apple profile** the user chose macOS, so the way down only avoids the drop: from `moderate`'s level
    at or just below the speed, one level every 20 s (`step`) down to Apple's level, the lowest speed too (no 90 s
    there), whatever the temperature and whoever made the heat: no hold for a process at work, and the reading of
    the cycle does not hold a level. From the maximum it takes 100 s. Meanwhile the status shows what is running,
    as in Power Nap: `profile` is `apple`, `reason: "curve"`, `curve` = the moderate curve, `level`, `target_rpm`,
    `down_in`, `down_to_rpm` from it, `down_hold` 20 and `descent` with `no_process`. The log line carries
    `(profile apple: coming down one level at a time before the fans go back to Apple)`. It is over at level 0.
    It also ends at once, and the Apple profile is then what it was before this change, when something else takes
    over: manual, quiet, max cooling or failed sensors, sleep or Power Nap, macOS keeping the fans or spinning
    them faster; and with another profile change.
- **Sleep and wake.** At `WillSleep` the daemon hands the fans to Apple, drops the hot-chip assertion and
  suspends the curve. A closed Mac can stay in DarkWake here. A second listener (`IOPMConnection`, optional
  private API) also hands the fans back before acknowledging loss of CPU power, including a sleep from
  DarkWake. Both notifications for one transition share the handback, the forced-sleep retries and the
  `sleep` event. The usual `Ftst` rules apply throughout (see Fans on other Macs).
  - Every cycle compares elapsed monotonic time with awake time. A difference over 0.5 s means the Mac
    slept. Even a short sleep restarts the average, descent, hold and temperature history. The old level
    caps the warm-up as before. Max cooling and sensor failure overrides survive until readings clear them.
    If no warning arrived, the first cycle or full-wake callback returns stale targets to Apple, except
    that a safety maximum stays in force without interrupting manual control or restarting the `Ftst` unlock.
    The log says `an unannounced sleep of N s`. This recovery cannot undo time in manual during sleep.
  - A fresh CPU-on notification after a CPU-loss warning ends that wait, even if the clocks saw no sleep.
    The next cycle applies full-wake rules if video is on and Power Nap rules otherwise.
  - While waiting after `WillSleep` with no CPU-loss warning or clock gap, the first cycle at or after 10 s checks
    for DarkWake once. It takes control again if powerd reported CPU on with video off, the Mac is on AC,
    `System Capabilities` reads 9 and `PreventSystemSleep` is active. The daemon only reads that assertion. Neither the lid nor
    `AppleClamshellCausesSleep` decides this. The assertion query leaves the power callbacks free to run.
    A CPU-loss warning cancels the check and starts a fresh wait. A full wake ends either wait at once.
  - Otherwise the fallback is 60 s awake after the warning. The optional listener logs its first failure
    per run. A missing dark notification rules out the 10 s resume for this wait only. Setup or acknowledgement
    failure disables early resume until the daemon restarts.
- **Power Nap (DarkWake).** A wake detected by the clocks, a CPU-on return with video off, or a resume after
  the 10 s check or 60 s fallback sets `"dark": true`. The following rules apply until the full wake or an
  accepted command.
  - the Apple profile runs the `moderate` curve with all its safety rules (max cooling, failed readings →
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
  A daemon that starts during a DarkWake (launchd runs it again after a crash, or after it left because the SMC
  could not be opened again) saw no sleep, so at start it asks macOS once, before the first cycle: when
  IOPMrootDomain's `System Capabilities` lack the graphics bit, or cannot be read, `dark` is true from the first
  cycle (in doubt, DarkWake). The log gives the value and the rules chosen (`start: System Capabilities 9, graphics
  off: Power Nap rules until the full wake`). An announced sleep followed by a clock gap and the full-wake notification give it too. After the start
  and after the full-wake notification the daemon watches the value for up to 120 s and logs once when graphics
  appear, with the delay (`System Capabilities 15, graphics on, 1.5 s after the full-wake notification`), or once
  that they did not (`System Capabilities still … 120 s after the …`).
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

## Quiet during calls

A temporary override the app asks for while a browser or a call app uses the microphone (the app decides when; the
daemon knows nothing about calls). It is not a profile change: `profile_ac` and `profile_battery` stay as they are
and nothing about it is written to the settings, except the energy mode it found and the one it set (below).

- **Lease.** `quiet <seconds>` (30–600) starts it, or renews it when it is already on: it then lasts until that many
  seconds from now, on the clock that also counts sleep. `quiet off` ends it. The app renews every 60 s with 150 s,
  and while the end-of-call question is open it sends `quiet 30`, so that an app that crashes then lets go within 30 s
  (a renewal replaces the deadline, shorter or longer; the app goes back to 150 s as soon as the question is answered
  or the call goes on); when nobody renews (the app quit or crashed), the daemon ends it by itself at the deadline and puts everything
  back. A daemon restart forgets it: the next renewal starts it again. The app sends its commands one at a time, in
  the order of the steps that made them, through a queue of at most 64: past that the oldest waiting command is
  dropped and logged (one line, then a count every 10 minutes). A fancurve that hangs holds each command up to about
  6.5 s, so the queue waits behind it: that is accepted, since order matters more than latency and a hung fancurve is
  rare. It keeps when the lease it gave runs out: if a sleep outlasted it, or fancurve no longer
  reports `quiet.active` (it restarted or was repaired mid-call), the app ends the call's quiet with `quiet off`
  instead of asking whether the call is over, since that question would start a new quiet. A quiet it holds until turned off (Stay Quiet, Quiet Fans with no call) is saved in the app's
  preferences; after a relaunch the app renews it while `quiet.active` is still true, and forgets it otherwise.
- **Fans.** The curve and manual mode are suspended and the fans are with Apple. What leads to maximum still does:
  max cooling (≥ 105 °C twice, until < 100 °C) and 3 failed readings go to max as without quiet, with every
  profile (the Apple ones too) and from a suspended manual (in doubt, louder). Short of that, with an Apple profile
  and no manual nothing changes for the fans.
  - Manual is suspended, not ended: `manual.active` stays true, `reason` is `quiet`, its timer keeps running and can
    expire. Max cooling during quiet ends it for good (`manual_off_max_cooling`), as it does without quiet.
    `manual` and `auto` are accepted during quiet and take effect when it ends.
  - Power Nap (`dark`): the curve runs as described under Profiles, quiet or not; nobody is on a call with the
    lid closed, and that is where macOS lets the Mac get hot.
- **Energy mode.** A call never raises performance (since 8 Dec 2026; it used to request Automatic in every
  case): on the active source High Power becomes Automatic, Automatic stays and Low Power stays Low Power, whether
  it is the mode found there or the user's choice. Before changing it, the daemon durably saves the observed mode
  and the mode it sets (`call_powermode_<source>`, see Settings). A choice made in Settings during the call waits
  until quiet ends or that source is unplugged, except Low Power, which applies at once; once the call holds Low
  Power on a source it keeps it until quiet ends. The other source can be changed immediately. Switching fan
  profiles leaves both choices alone. A change made directly in System Settings during the call releases that
  source for the rest of the lease. A Low Power that the call before left on the source, because the write that
  puts the saved mode back has not gone through yet, is not kept by a new call: the saved mode decides, until a read
  shows it gone or the new call chooses Low Power itself, also when the new call's own write of Automatic times out
  (a daemon restart is not that case: the call it renews keeps its own Low Power). Quiet fan control continues. A Mac
  without High Power follows the same rules through `lowpowermode` (see Energy mode chosen by the user). Where
  `pmset -g custom` reports neither key for the source only the fans part applies.
- **Low Power step.** Awake, when the average reaches 90 °C or one reading reaches 100 °C, the call's mode becomes
  Low Power instead of the fans getting louder: on the source in use, and on the one the Mac switches to, until
  quiet ends, unless the user released the source that held it (a change in System Settings): the step then ends,
  and the other source does not inherit it, also when the Mac moves to it before the next read. The fans stay with Apple, and max cooling still goes to maximum on top of it. A renewal keeps it, the
  next lease starts without it. It is not taken on a released source, on one with no energy mode (neither `powermode`
  nor `lowpowermode`), or where the call already holds Low Power. `quiet.low_power_since` shows it.
- It requires write access (see Socket); a renewal is not "a person at the Mac": it does not end `dark` and
  does not start an extra cycle.
- Events `quiet_on` and `quiet_off` (arg 1 when the lease ran out, 0 when asked); a renewal raises none.

## Energy mode chosen by the user

`energy-mode ac|battery|all 0|1|2` sets macOS's energy mode (0 Automatic, 1 Low Power, 2 High Power) for one power
source or both, as `pmset -c|-b powermode` would, without a password. It requires write access (see Socket).

**Macs without High Power** (since 9 Dec 2026). macOS has `powermode` (0, 1, 2) only on the Macs with High Power. The
others, for example a 16" MacBook Pro M1 Pro on macOS 27.2, have only `lowpowermode` (0 Automatic, 1 Low Power) in
`pmset -g custom` and `pmset -g cap`; before this change the daemon found no mode there at all (`no powermode for ac`).
Now, per source, it reads `lowpowermode` when the section has no `powermode` line, takes its 0 and 1 as the same
numbers, and writes with `pmset -c|-b lowpowermode 0|1`. Any `powermode` line keeps the source on `powermode`, whatever
its value: one it cannot read leaves the mode unknown, never `lowpowermode`'s. In each key the last line with a value
read wins (a value as C's `%d` reads it). Every rule below and under Quiet during calls (the choice, the pending and
saved modes, the call's Automatic and its Low Power step, the restore on stop, changes made in System Settings) runs
unchanged on those numbers. High Power is never written there:
- `energy-mode` with 2 skips such a source, as one with no mode. When that leaves no requested source the reply is
  `error no high power` (or `error no powermode` when no requested source has a mode at all), and nothing is saved.
- A 2 already in the settings stays there (a command accepted before the first read, a retired `high-power` profile
  migrated, a High Power saved before a call, or a Mac with High Power whose `pmset` left the `powermode` line out for
  a while). On a source whose last read found only `lowpowermode` it is planned as Automatic, the nearest mode, never
  as the mode macOS has: what is written there, what a read-back is checked against, what a change in System Settings
  is told from, and what the status shows in `energy_override` (`after`, `choice`) all use Automatic in its place. So
  the end of a call that saved High Power puts Automatic back, not the call's Low Power, and a later read that finds
  `powermode` again plans High Power as before. Settled as Automatic, a choice of 2 is confirmed like any other.
- A choice of 2 still waiting (`pending`) when it is planned as Automatic is reported for that pass as `no high power on
  <source>` (the app says "This Mac has no High Power Mode."). The first read after a start says `…: powermode 2 (High
  Power) is not on this Mac: Automatic in its place, in effect`, or `…: writing Automatic in its place`.
- `pmset` is never started with a mode its key does not take. Should a write ever ask for one, the status says `no high
  power on <source>`, or `no powermode for <source>` where the source has no mode, never `pmset failed`: pmset did not run.

`pmset -g cap` cannot tell the kind of each source instead: it lists only the power source in use.

The log names the kind of each source at the first read that finds it, and again only if it changes: `power mode
(ac): this Mac has no High Power: lowpowermode, Automatic or Low Power` (a Mac with High Power says nothing new at
start; after a change it says `… this Mac has High Power: powermode, Automatic, Low Power or High Power`). The other
log lines keep the numbers above and the word `powermode` on every Mac. The status says the kind in
`energy_high_power`, so the app offers High Power only where there is one.

The command durably queues the latest choice for each requested source, including while its first read is
in progress. Its reply is `ok pending`. The app also accepts the older daemon's `ok`. A source whose last
completed read lacked a mode is skipped, and so is a source without High Power for a 2. When that applies to all
requested sources the reply is `error no high power` if any was skipped for High Power, else `error no powermode`.
A choice delayed by a call is shown as the mode to use afterwards.

A single child runs `pmset -g custom` or `pmset -c|-b powermode 0|1|2` (`lowpowermode 0|1` on a source without High
Power) via `posix_spawn`. The daemon drains
its pipe and reaps its PID with `waitpid(..., WNOHANG)` between socket polls and fan cycles. While a child is
running, the loop polls every 50 ms (up to 51 ms after rounding). On the first poll at or after the five-second
deadline it sends SIGKILL to a still-running child and reports a timeout.
It waits for the reap before starting another child. A write is followed by a fresh read of both modes, even
if the write failed. The latest desired value per source replaces intermediate requests during this exchange.

Precedence on each source is the call's mode (Automatic or Low Power, see Quiet during calls) for an active,
unreleased call, then a pending user choice, then the mode saved before the call. A confirmed choice needs no further write. The daemon keeps the pre-call mode
until read-back confirms the restoration. If macOS refuses a choice, the status names the source and mode,
and a saved mode is still available to restore. Failed restores are retried on the next minute's read.
A write killed at the deadline is not a refusal: the choice stays queued, the status says `pmset timed out`
and keeps the target in `energy_mode_pending`, and the write is tried again on the next minute's read. The error
stays in the status until that target is in effect or no longer wanted, not only for the pass that timed out. The
log has the first attempt and the first timeout of a target (`power mode (ac): pmset timed out writing powermode 2
(attempt 1): tried again at the next read, in 55 s`), then one line when the run ends, with the attempts and the
timeouts: `… powermode 2 in effect after 3 attempts (2 timed out) in 120 s`, or `… stopped writing powermode 2 after
… : <why>`.
A section with neither a `powermode` nor a `lowpowermode` line means unknown (-1) and leaves outstanding work on disk.

### Energy mode changed outside fancurve

The daemon reads both modes at startup, after energy or call changes, on a source switch during a call and
at least once per minute while awake and idle, sooner when macOS announces a change. An observed change on a
source previously held for a call releases that source for the rest of that call, including after an
unplug/replug. Its saved and queued modes are discarded. A new call may lower it again. An explicit choice in
Settings can be applied on a released source. A source just entering quiet saves the mode actually observed there.

Each write retains its source and target until a successful read-back of that source. This includes timed-out
writes and reads with a missing line. An unreadable sample also preserves the last mode observed under quiet
so a later external change is recognized on release. The other source is tracked independently.
Confirmed preferences follow subsequent changes in System Settings, including changes while the daemon was
stopped. A change between a read and a write on the same source can be overwritten by the write.

macOS announces a change of its energy preferences with the Darwin notification
`com.apple.system.powermanagement.prefschange` (since 28 Dec 2026). The daemon registers for it at startup and looks
once per pass of its main loop, without a thread. The signal says that something changed, not what, and any local
process can post it: it only brings the once-a-minute read forward, so a change made in System Settings is in the status
within two cycles. The read, and what it decides, are the same as the minute's. The name is not documented by Apple, so
the minute's read stays: it finds a change that was not announced. Limits:

- A signal starts a read no sooner than 5 s after the start of the previous one. One that comes earlier, or during a
  read, is kept and served by one read when the 5 s are over: the last change is always read.
- The daemon's own writes are announced too. Signals up to the start of the read-back are covered by it, and those in
  the 2 s after a write count as its own and start no read; someone else's change in those 2 s waits for the minute.
- A pass that ended with an error or a refusal keeps its minute, whatever is announced: a signal never brings a failed
  write's retry forward, and the error stays in the status as long as before.
- When a read started by a signal leads to a write (Low Power turned off at L1 and set again), signals wait for the next
  minute's read: two tools undoing each other write at most twice a minute.
- Asleep and in DarkWake a signal starts nothing. It is kept for the full wake. A stop does not wait for one.
- If macOS refuses the registration or a check, the log says so once and the minute's read goes on alone.

A daemon that died during a call starts with the mode saved before that call still on disk, next to the mode the
call set (`call_powermode_<source>`, written before pmset ran). Its first read decides: with Automatic, the call's
recorded mode or the saved mode in macOS, the saved mode is put back as before. Any other mode was chosen by
somebody meanwhile: it stays, as the user's choice, and the saved one is discarded. So a restart during quiet's Low
Power step does not take that Low Power for the user's choice (before 8 Dec a call only set Automatic and the file
had no field for this). Automatic set by hand while the daemon was down still counts as the call's. The same holds when the app
renews the call before that first read: a Low Power chosen meanwhile is adopted as the choice, never written over,
and a call never raises Low Power, whatever mode is saved (`call_mode`). The first read logs one line per source with what macOS has and what the
daemon does with it, and why: `power mode (ac) at start: macOS has powermode 1: adopted as the choice: a call had
saved powermode 2, and macOS has neither it nor Automatic`, or `…: putting back powermode 2, saved before a call`.

### When the daemon stops

On SIGTERM, bootout or shutdown the daemon first finishes fan handback, including the existing maximum-speed
fallback and retries. Only then may it spend up to five seconds finishing energy work. It ends quiet, reads
the modes and restores the user's choice or the saved mode. A child still active at the stop deadline is
killed. Unconfirmed work survives for restart or uninstall. The app's Remove waits for fan handback first,
then checks the settings for unfinished energy work. Handed back means proven, and Update and Repair judge the same:
no fans, or every fan on automatic with `Ftst` at 0 or absent. A reading with fans and `Ftst` unreadable never ends
the wait before its limit (the next read, 0.5 s later, decides) and is never reported as back: a daemon that reads it
so can't clear `Ftst` either, and holds the fans in manual at maximum, except one macOS still holds (raw mode 3),
which it leaves alone (`hold_max`). A Mac without fans ends the wait at once, whatever `Ftst` reads, and the limit
ends it on any reading. When the daemon's status isn't fresh (not running, or just woken) Remove waits the same way
for up to about 10 s (the last read can land one poll after the limit), for a daemon alive with a stale status (just
woken, just started by launchd); with a fresh one, up to 95 s. A crash or power loss leaves the same durable settings.
Once the fans are handed back, and not before (a log line is file work), the log says who asked, `stopping:
signal 15` (15 from launchd or `kill`, 2 Ctrl-C, 18 Ctrl-Z), and then `stopped: fans on automatic`.

If the required `IORegisterForSystemPower` registration fails at startup, the daemon runs its normal fan handback and exits with an
error so launchd can retry. It enters the control loop only after registration succeeds.

launchd gives the daemon 90 s to stop (`ExitTimeOut` in both plists; it was 30). A stop takes a few seconds as a
rule; with ten fans whose SMC confirms every write and changes nothing it took 49 s in the simulator (the cycle in
progress, then the handback with its retries). Allowing another 10 s for a stuck `Ftst` and 5 s for energy
restoration gives a 64 s budget for that scenario.
`sim/run.sh` measures it ("stop10") and fails if either plist allows less than that plus 15 s.

## Fans on other Macs

The daemon finds out what the SMC of this Mac offers; it never writes a key it has not found with the expected type.

- **Fan count.** `FNum`, at most 10 (it was 4): fans 0 to 9, one digit in the key names. Every fan is driven the
  same way and has its object in the status `fans`. On a Mac without fans (MacBook Air) the key does not exist: the daemon stays up
  with zero fans for the sensors, the history, the processes and the energy settings. No curve runs and nothing
  is written to the SMC: the status has `"fans": []`, `"curve": null`, `"reason": "apple"`, level 0, also with
  `moderate` or `aggressive`; there is no max cooling and `manual` is refused with `error no fans`. The app shows the
  temperature, the sensors, History and Processes, no fan rows, and the card "This Mac has no fans"; it hides the
  manual slider. Every minute the daemon counts the fans again, on every Mac: when the count has grown (the SMC was
  not ready at boot, or showed only some of them) the new fans are driven from that cycle on; a count that reads
  lower is ignored, so a fan the daemon may be driving is never dropped.
- **Mode key.** `F<n>md` (M5, Mac Studio M4) or `F<n>Md` (M1 to M4), probed once on fan 0. Values: 0 automatic,
  1 manual, 3 automatic held by macOS (`thermalmonitord`, M3 and M4 laptops). 0 and 3 both mean "with Apple".
  With neither key the daemon writes nothing: the fans stay with Apple and show `"error": true`.
- **Targets.** `F<n>Tg`, `F<n>Mn`, `F<n>Mx`, `F<n>Ac` are `flt` on every Apple Silicon Mac. The SMC does not enforce
  the limits, the daemon does, and runs each fan's curve levels on them (see Each fan's levels). On `F<n>Md` Macs it writes the target only after the fan is in manual, and writes 0
  when it gives the fan back, so a target of ours is never taken for Apple's. Where the target is written first
  (`F<n>md`) a take that fails can leave our number on a fan still in automatic: the daemon remembers it, and does
  not take it for Apple spinning the fan that fast (the fan stays in error, `by_apple` false).
- **`Ftst` (M3 and M4 laptops).** There macOS holds the fans and refuses manual mode. When a fan refuses, and the key
  `Ftst` exists, the daemon writes `Ftst = 1` and tries again every second: macOS lets go after about 4 s. While
  `Ftst` is 1 every fan is ours ("never below Apple" cannot apply: Apple's target is gone), and none is left in
  automatic, where nobody would drive it. Three rules, all on the loud side:
  - **Never a fan nobody drives while `Ftst` is 1.** A fan counts as driven only when it reads manual with a target
    that is a number, not below what was asked and inside its limits. A fan whose target the SMC does not confirm
    gets its maximum written; if that does not hold either, or its mode cannot be read, or it refuses manual though
    macOS has let go of it (raw mode 0), or its target cannot be read, then in that same cycle all the fans go back
    to Apple with `Ftst = 0`, in error, and the unlock is tried again. (A fan macOS still holds, raw mode 3, is
    macOS's: it is waited for.)
  - **All the fans or none** (since 10 Dec 2026). While a fan has never had plausible limits (see Each fan's levels)
    `Ftst` is not touched and no fan is taken, at max cooling and with failed readings too: that fan cannot be put in
    manual, as there is no target to write, and with `Ftst` at 1 nobody would drive it. Every fan stays with macOS and
    shows `"error": true`, that one also `"no_limits": true`, and the status has `"fans_by": "limits"` whenever the
    profile, manual mode or max cooling would drive them; each cycle line ends `(a fan has no plausible limits:
    with Ftst they all stay with Apple)`. The log says `fans stay with Apple: fan 1 has no plausible limits, and with
    Ftst fancurve drives all of them or none` once, and `every fan has plausible limits now: fancurve drives the
    fans` when they read right; the fans are taken from that cycle, as usual. (Until then every cycle that took the
    fans unlocked, found that fan driven by nobody and gave them all back: they went back and forth between macOS and
    the daemon, and max cooling never held.) A fan that once had plausible limits keeps them, so this only happens
    from start until the first good reading.
  - **Giving back is every fan to automatic, then `Ftst = 0`.** When the fans go back to Apple (Apple profile, level
    0, sleep, stop, macOS not yielding) each fan gets one write to automatic and `Ftst = 0` follows at once; the
    fans that did not confirm are tried again after it, so one slow fan does not keep the others waiting with
    `Ftst` at 1. No fan is given back alone while `Ftst` is 1.
  - **A read of `Ftst` that fails is never a 0.** Only "key not found" on a Mac where `Ftst` was never read or
    written means the Mac has none (M1, M2, M5). Any other failed read counts as 1: the fans are not given back as
    if macOS had taken them, the unlock is asked for all the same when a fan refuses, and every fan shows
    `"error": true` until `Ftst` reads again. The log line at start says which of the three it found.
  - If `Ftst` does not go back to 0 (three writes, each read back), macOS does not take the fans: the daemon puts
    every fan in manual at its maximum, checks each one, and shows `"error": true` with `"fans_by": "max_held"`. While that lasts nothing lowers
    them: not the curve, not manual, not a restart (a daemon that starts and finds `Ftst` not 0 with every fan in
    manual at its maximum goes on holding them). It writes `Ftst = 0` again every cycle, during sleep too; when it
    clears, the fans go back to Apple and control resumes as usual. That is the one case in which `Ftst` is cleared
    with the fans still in manual: at maximum they are safe, and on automatic with `Ftst` at 1 they would not be.
  - A fan that cannot be held at maximum in that state is driven by nobody. The log says which fan, at once and
    then once a minute, and when it is held again; the status says `"fans_by": "nobody"` and that fan has
    `"by_nobody": true`; the daemon retries every cycle. While it lasts idle sleep is
    refused (`kIOMessageCanSystemSleep`); a forced sleep (lid, Apple menu) cannot be refused: the daemon retries
    for up to 10 s, then lets it through and the log says what was left. Stopped in that state it also retries for
    10 s, leaves what it could in manual at maximum and exits with an error, so launchd starts it again.
- **When macOS does not yield.** If a fan still refuses after 30 s (under heavy load macOS may not let go), or macOS
  takes back a fan we held more than 3 times in any 5 minutes, the daemon gives every fan back, clears `Ftst` and
  leaves them to Apple for 10 minutes: it does not fight macOS. Meanwhile every fan has `"error": true`, the status
  has `"fans_by": "macos"` and `fans_by_until`, and `reason`, `level` and `target_rpm` keep saying what the profile
  asks for. An accepted command ends the wait at once.
  - During the 30 s a refused fan already has `"error": true`: at once on a Mac without `Ftst`, after 10 s where
    `Ftst` is being tried (a normal unlock takes about 4), and until the fan is really commanded.
  - Never at the top level (`level` 6: max cooling or failed sensors): there is no 10-minute pause, and one already
    running ends. A fan the daemon does drive is not given back because another refuses: without `Ftst`, or with
    at least one fan of ours in manual, everything stays as it is and the refusing fan (with Apple, or still held
    by macOS) is tried again every cycle, in error. (It used to give all of them back and start over, so a healthy
    fan dropped to automatic for a cycle, again and again.) Only when no fan is ours after the 30 s is the unlock
    removed and asked for again from the next cycle, for as long as the level lasts.

## A fan that does not turn

Since 9 Dec 2026. On that day a 16" MacBook Pro M1 Pro (fans 1499 to 4296 and 4744 rpm) turned Quiet Fans on and off
two seconds apart, right after a stress test. The daemon handed the fans to Apple (mode 0, target 0) from about 4500
rpm, then took them back at 5000. The SMC confirmed mode and target, but both fans read 0 rpm (`F<n>Ac`) for about
13 s, then spun up past their maximum. The daemon checked mode and target only, so it wrote and logged nothing, and the
status said level 4 with no error. A likely cause, not verified, is that the fan controller does not restart a fan that
is still coasting after a stop. From a long stop the same fans pass 3000 rpm within 6 s. Preventing it (for example
keeping the fans in manual through a short quiet, or waiting before taking them back until they turn) waits for the
maintainer's experiment on that Mac, which hands the fans back and takes them again after 2 s and after 20 s: until
then the cause is a guess, and the daemon only notices the fan and runs it at its maximum.

- **The rule.** A fan is not turning when the daemon holds it in manual (mode and target confirmed in that cycle), with
  a target at or above the fan's minimum, and it has read under 100 rpm for 10 s or more in a row. It is checked every
  cycle, on the rpm the cycle reads for the history. A reading that cannot be taken, or no fan could reach, proves
  nothing either way: the count goes on, and a fan already not turning stays so. So does a mode that cannot be read on
  a fan the daemon held: that is no proof it let go of it.
- **While it lasts** the status has `"not_turning": true` on that fan. From the next cycle the fan's target is its
  maximum: the mode and target are written again once, even when the fan already has its maximum, then held there.
  A cycle that cannot write it (its mode unreadable) leaves that write due for the next one. The fan stays in manual:
  no mode 0 is written for it and nothing is handed back for it, so it is never left with nobody driving it, `Ftst` or
  not. This holds whatever drives the fans: the curve, manual mode, max cooling or failed sensors. In manual mode,
  `target_rpm` keeps fan 0's manual rpm.
- **It ends** when the fan reads 100 rpm or more; its target goes back to what the profile or manual mode asks for in
  the next cycle. It also ends the moment the daemon lets go of the fan: in a cycle (Apple's profile, quiet, macOS
  taking it back, a failed write) or outside one, when it hands every fan back for sleep or a stop. Nothing of the run
  is left after a hand-back, so the fans taken again at a wake get what the profile asks for, and a fan that still does
  not turn is counted from 0. More than 30 s between two cycles of a run (a Power Nap that went back to sleep without a
  word, an SMC that hung) ends it too, and the count starts again from the reading after the gap.
- The status says it only while the daemon holds the fan, or cannot tell (its mode unreadable), and never while
  `asleep` or `stopped`.
- The log has one line when it starts and one when it ends (see `docs/LOGS.md`), per fan, at most once every 10
  minutes. A later line counts the ones not said. Each end says what is known: the fan turns again, fancurve let go of
  it, or a gap without readings (the time before it and the gap, never one span across both). The status says it
  every time.

## Keep the Mac awake while hot

Setting `keep_awake`, on by default. Once the average has been ≥ 68 °C for 30 s in a row, fancurve holds an
`IOPMAssertion` of type `PreventUserIdleSystemSleep` named "fancurve: chip is hot". (Since 7 Dec; it used to take
it at the first such reading, and a spike of one reading then kept the Mac awake for the 3-minute minimum: 6 of
the 11 times it was taken in 15 hours.) The 30 s also count while it may not be taken (setting off, battery low,
Power Nap), so when that ends on a chip that has been hot all along nothing waits; a restart of the average (wake,
a gap in readings) starts them over. It releases it when the average stays below 64 °C for 3
minutes or when the setting is turned off. The display still sleeps. Applies with every profile. It is released
before the Mac sleeps and is not taken during a DarkWake (Power Nap), only after a full wake: a Mac closed while hot
must be able to go back to sleep.

On battery (it used to be power adapter only) it applies only while the battery is above 20 %: the charge is read
when the Mac moves to battery and then once a minute, and only when it matters (setting on, on battery, not in
Power Nap). At 20 % or less, or when the charge cannot be read, the assertion is released and the status says
`"keep_awake_blocked": "battery_low"`. A power source that cannot be read counts as the battery for this rule (it
used to count as the power adapter, and a Mac at 10 % was kept awake): `power_source` still says `ac`.

## Awake with the lid closed

**Stay awake on power** is off by default. It requires a fan-equipped notebook on AC, the console user's live lease,
an open lid, SleepDisabled clear and valid readings below 80 °C for the chip and its moving average and 38 °C for
the battery. Then fancurve holds a root-owned `PreventSystemSleep` assertion called
"fancurve: awake with the lid closed". Once armed, it prevents idle sleep on AC even with the lid open.
The display can still turn off. The lease counts seconds awake: time asleep does not use it up, since an app that
slept with the Mac could not renew it. The lease and assertion ID are process-local. macOS releases the assertion
on daemon exit or death. The daemon drops it on stop after handing back the fans, at L2, or whenever arming becomes
invalid with the lid open. After startup, a fresh lease and an open lid are required to arm again.

Once armed, a short peak of heat with the lid open does not disarm (since 25 Dec 2026; before, any reading or average
at 80 °C did). The chip disarms when its moving average stays at 85 °C, or at the L2 threshold when that is 80 °C, for
30 s in a row, and at once on Max cooling, a lost reading or an average that is not ready. The 30 s count with the lid
closed too. Two readings in a row of 100 °C or more disarm at once only while Low Power is already on and not
fancurve's own, or the mode is not known: otherwise closing the lid there leads to L1, not to sleep (since 26 Dec 2026).
The battery at 38 °C and every other condition disarm at once. After that, and after a lid that opens at L1 or above,
arming asks again for both chip values below 80 °C.

The lid, SleepDisabled, console UID and battery temperature are sampled every 10 s. The lid is also read right before
the assertion is taken: unless it is certainly open, nothing is armed. The console name and UID are
never logged. The app supplies the external display bit on each lease renewal, using its online screens and each
screen's built-in status. Missing, expired or non-console information counts as no display, and so does a report from
before a sleep of 1 s or more, until the app renews the lease (since 27 Dec 2026; before, it lasted as long as the
lease). The provisional registry reading is diagnostic only for the ladder. During closed-lid operation Apple and
Moderate run the Aggressive curve. Each fan takes the higher of its curve target and the manual target, with macOS
retaining any fan it already drives at or above that speed. Quiet Fans is suspended, and the hot rule is released
when the live lease reports no external display.

- L1 requests Low Power on AC through the asynchronous power-mode reader/writer. It trips on one chip reading of
  100 °C or more while Low Power is off and can be asked for (`spike`), a chip average of 85 °C, or the L2 threshold
  when that is lower, for 60 s, battery temperature of 40 °C, or sustained maximum fan speed with the chip average at
  or above 80 °C for 120 s. The prior mode is saved before a write. It returns with the lid open, the chip average
  below 80 °C and battery below 38 °C, when L1 ends with an external display, or during an orderly stop. With the lid
  open, after five minutes without a usable battery reading, the chip average can authorize restoration on its own.
  Low Power comes before sleep (since 26 Dec 2026). Two chip readings in a row of 100 °C or more (`spike`) and the
  average at the L2 threshold for 60 s (`trip`) don't lead to L2 until Low Power has been in effect for 60 s. That
  time starts when a read-back shows the mode fancurve wrote, and it never starts over at L1. Until it ends, the fans
  are at their maximum (`reason: "lid"`) from the first reading of 100 °C, or from the `trip`. When it ends, only the
  heat there is then counts: two readings in a row of 100 °C, or the average at the threshold for the last 60 s, trip
  L2. From then on they trip it as soon as they are met. There is no wait when Low Power was already on before L1, is
  refused, reads back off (also after a write that timed out), or is not in effect 10 s after L1 asked: L2 follows at
  once if one of the two was met. A read of the modes that fails or shows none on AC says nothing (since 27 Dec 2026;
  before, it ended the wait): neither the 10 s nor the 60 s end or move, and only a read that shows another mode ends
  them. While the ladder is armed, a mode left unknown is read again at the next cycle, 6 times in a row at most, then
  once a minute. A change that macOS announces is read at once (see Energy mode changed outside fancurve): it ends the
  wait, or has Low Power set again, sooner than the minute's read would. Low Power found in effect after the 10 s still
  has its 60 s, for heat that comes later. One reading of 100 °C on its own never leads to L2. So a closed Mac that stays at 100 °C is at L2 no later than 70 s after the first
  of those readings (75 s if the power mode was not known yet at that one), and one whose average stays at the
  threshold no later than 130 s.
  L1 counts its hot time, from 0 when it begins, or from what an L1 that ended with the lid closed left (below): the
  seconds with the chip average at 80 °C or more or not ready, or the battery at 38 °C or more. Below both, the count
  stands still for the first 60 s in a row and then goes back at the same pace, down to 0. Ten minutes on the count trip
  L2 (`l1_too_long`).
  Without an external display, a Mac that has cooled stays awake at L1, in Low Power, until the lid opens. With one,
  since 27 Dec 2026, L1 ends with the lid closed: the live lease reports the display (in doubt, none), chip average and
  battery have been below both limits for long enough in a row, no reading is at 100 °C and the fans are no longer at
  their maximum for Low Power. The level goes back to 0 and `trip` to null, the regime goes on, and the prior mode
  returns. Later heat starts from L0 and asks for Low Power again. The new L1 has 60 s of Low Power of its own, unless
  its count reaches ten minutes first: then L2 (`l1_too_long`) comes before they are over.
  Long enough is 60 s the first time. Heat that comes back is mostly the same load, which the returned mode heats up
  again in seconds, so each L1 that begins less than 30 minutes after the last one ended wants twice the time of the one
  before: 2, 4, 8 minutes, up to 1 hour. It is 60 s again when the lid opens, after 30 minutes without an L1, asleep or
  awake, and after a single sleep of 30 minutes or more at L1. A shorter sleep at L1 keeps the time wanted, and the
  normal seconds start over as after any sleep. The daemon keeps this in memory only: one that starts with the lid closed
  has no L1 until the lid has opened. (30 minutes: in the thermal model of 27 Dec 2026, 172 of 175 steady loads stay
  within two L1 an hour over 8 h, and a load of 5 minutes every 45 has Low Power for 9 % of the time; with an hour it
  is 52 %.)
  An L1 whose count has reached five minutes ends only with the count back at 0, the first one too: with more left, the
  same load again would reach ten minutes although Low Power cools it. So a steady load that Low Power cools each time in
  less than ten hot minutes never leads to `l1_too_long`, with a display as without one.
  Low Power that is still on because its return has not taken effect is fancurve's own: it is asked for again, and the
  saved mode stays. L1's count is not new: it goes up only at L1, stands still at L0 while hot, goes back while cool,
  and the next L1 goes on from there. So a Mac that stays warm after the return to L0 but below L1's limits, for example
  at a steady average of 82 °C, stays awake at L0 in its own energy mode, like one that never was at L1. The mode
  returns on the same conditions, at L0 and with nothing armed, when the daemon starts with the lid closed after an L1,
  or when the lid opens at L1 and closes again before the Mac has cooled.
- L2 holds maximum cooling and releases the lid assertion. After L1's wait, it trips at the chosen chip-average
  threshold for 60 s or on two chip readings in a row of 100 °C or more. Without any wait, it trips on Max cooling,
  battery temperature of 45 °C, maximum fan speed with the chip average at or above 85 °C for 300 s, or ten hot
  minutes at L1. A lost reading, unplugging power, lease expiry, console change, turning the setting off or
  SleepDisabled appearing also trips it.
  It asks for sleep with a plain `IOPMSleepSystem` and asks again every 15 s while the sleep is unconfirmed. After a
  thermal trip every request from the second on carries the sleep reason `Dark Wake Thermal Emergency`. After any other
  trip the requests stay plain until a thermal limit of L2 or Max cooling is reached, and the next one carries it.
  While another process holds `PreventSystemSleep`, macOS accepts a plain request and then drops it; one with that
  reason goes through (macOS 27.3). When macOS refuses the reason with any error but NotPermitted, a plain request
  follows at once and its result is used, but the two still count as one request with the thermal reason.
  A sleep of 1 s or more clears the attempt. A wake with
  the lid still closed starts a new attempt. When the CPU is back sooner, or the announced sleep never came, the
  attempt goes on: failures from before it no longer count, and it counts as one itself, so a Mac that keeps
  coming back at once still reaches L3. The latch clears when the lid opens. Fan handback uses the normal
  sleep notices, with the same Ftst retry budget and fallback.
- L3 needs two failures in 90 s of requests with the thermal reason, or a NotPermitted result of any request (sleep
  is off for the whole Mac), and battery ≥ 55 °C, battery ≥ 50 °C and rising, or 180 s of Max cooling. A request fails
  when macOS refuses it or the Mac is still awake 15 s later. The failure of a plain request doesn't count, while a
  sleep that ends within a second counts whatever its request. When no request works, L3 is possible about 45 s after
  a thermal trip, or 30 s after the guard's first request. Each battery temperature threshold uses two readings, 10 s apart.
  L3 waits while a fresh lid reading says open, or while the two sources differ on a lid last read closed.
  Before starting `/sbin/shutdown -h now` the daemon clears the lease, saves `lid_awake=0` and replaces
  `/var/db/fancurve/last-shutdown`. While L3 still holds and the Mac is awake, the daemon starts another
  helper no sooner than 30 s after the previous attempt, with at most one child at a time. No helper starts while
  the Mac is asleep or waiting for an announced sleep, and the same fresh lid reading comes before each one. It
  rate-limits repeated log lines to one per hour per outcome. The app shows the shutdown request once after login.
  Only an explicit enable turns the setting back on.
- The durations that trip a level are time awake. After a sleep of 1 s or more those conditions start over (average,
  fan speed, spikes, battery readings, Max cooling and L1's 60 s of normal temperatures), and so do the 30 s that
  disarm with the lid open. L1's count of hot time and Low Power's 60 s go on from where they were. Level and latch
  stay. For the normal time that L1 wants with an external display, see L1.
- The watchdog releases the app's own Keep awake assertions while the fan service is stale or unreachable, a lease
  is refused, or L2/L3 has tripped. It preserves the user's Keep awake choice.

The lease, ladder, latch, guard and shared sleep retry state each occupy one fixed-size slot. The shutdown record holds exactly 128
bytes, `shutdown <unix seconds> <reason>` with a lowercase ASCII code, spaces and a final newline. The daemon writes
one record atomically and syncs it. For a ladder shutdown, startup recovers an interrupted disarm when the record is newer
than settings still showing an enable. A guard record prefixes the on-disk reason with `lid_guard_` so it cannot disarm the
ladder at startup. Status publishes the reason without that prefix. If both files are unwritable, the daemon still
prioritizes thermal shutdown.

### Guard for other apps

**Step in when a closed Mac gets hot** is enabled by default on notebooks, including fanless MacBook Airs. It checks
a certainly closed lid while the CPU is awake and sleep is not under way. The first intervention requires at least
30 s in those conditions and a valid chip average, including after a wake with the lid still closed. The guard waits while the ladder owns the
closed-lid regime, is latched or is above L0. This also covers a ladder lease expiring with the lid still closed. The
daemon keeps no information about the app holding the Mac awake.
An opening and reclosing between two lid polls preserves the accumulated time if the Mac stays awake and neither poll sees it.

An external display makes the guard idle whenever any source detects it: the registry, a live
`lid-guard-display` report from the console user, or the display bit in that user's live lid lease.
A zero report affects only its own source. Before requesting sleep, recording L3 or starting its helper, the
guard checks the lid and uses a fresh registry reading if neither live report indicates a display. Reports
expire in seconds awake. Confirmed sleep clears the display observations used by the guard, the lease's display bit
included, which the hot rule and L1 use too.

- The guard asks at a chip average of 85 °C for 60 s or two battery readings of at least 40 °C. With no answer,
  Low Power is requested after 20 s awake, including with notifications off or with the app closed.
- A chip average of 90 °C, two battery readings at 45 °C, or **Let It Sleep** starts the ladder's verified sleep
  and retry path. All the guard's requests, the first and the answer's included, carry the thermal reason: the guard only acts
  when another app keeps the Mac awake, and a plain request would be dropped. **Keep Awake** suppresses chip trips until the lid opens. The fixed battery limits still apply
  at each step. An unanswered question can still be answered after Low Power. An answer closes it.
- If sleep fails, the guard uses the ladder's L3 conditions and shutdown helper. Battery ≥ 55 °C, battery ≥ 50 °C
  and rising, or 180 s of Max cooling can qualify. Keep Awake still suppresses the Max cooling trip. SleepDisabled
  can prevent the sleep requests from taking effect. If temperatures have been normal for 60 s without a confirmed
  sleep, the guard stops retrying and releases maximum fans. It returns to Low Power if in effect, or to idle. New
  heat can trigger it again. Guard shutdown leaves the saved settings enabled.
- Battery thresholds use two readings 10 s apart. A fanless Air uses both chip and battery temperatures. A lost chip reading
  stops the average from tripping the guard. Sensor failure and Max cooling retain their normal fan priority.
- From the question on, Apple and Moderate run the Aggressive curve. The higher of the manual target and
  the curve is a minimum. A fan macOS is already driving at or above that speed stays with macOS. Quiet Fans is suspended.
  From the sleep request on, the guard asks for maximum fans and releases the hot rule. Sleep, DarkWake,
  verified retries and handback follow the same path as the ladder. A confirmed sleep resets the guard's current
  state, question, timers and battery samples. It preserves any Keep Awake answer and the saved modes for restoration.
- L1 and the guard's Low Power take precedence over a call's energy mode, followed by the user's choice. The
  guard applies Low Power to the source in use and restores the source it leaves. It saves the previous mode before
  each power-mode write. It puts the mode back with the lid open or an external display connected, once the chip
  average is below 80 °C and the battery below 38 °C. With the lid certainly open, five minutes without a usable
  battery reading allows restoration on the chip average alone. An unreadable battery with the lid closed cannot
  end a sleep attempt or authorize restoration on docking. Turning the guard off or stopping the daemon also requests restoration at once. The two
  saved values let the daemon recover the previous modes after a crash, service restart or reboot.
  An older daemon installed by hand after a crash may discard pending guard snapshots when it rewrites settings.
  The uninstall fallback restores either lid snapshot only while that source still reports Low Power.

### The dev build

`scripts/dev-daemon.sh build` compiles `build/dev/fancurve-dev` with `-DDEV_PROBES`, for owner tests R6, R7 and R9.
`sudo scripts/dev-daemon.sh start` runs it in the foreground from a copy only root can change, and shows its log. It runs next to the
installed service and never drives the fans: `smc_write` refuses every write at compile time, and the cycle reads no
`Ftst`, moves no fan and gives none back, at sleep included. It writes no power mode. It holds the same lid assertion and asks for sleep for real. Its own paths:
`/var/run/fancurve-dev/` (socket, status, lock), `/var/db/fancurve-dev/`, `/Library/Application Support/fancurve-dev/`
and `/var/log/fancurve-dev.log` / `.err`; `keep_awake` is off by default. A dev app reaches it with `FANCURVE_SOCKET`,
`FANCURVE_STATUS`, `FANCURVE_DB` and `FANCURVE_SETTINGS`. `trust-app APP` writes `client-requirement` in the dev
settings folder as `install.sh --trust-app` does; `cmd "LINE"` sends one line with `nc -U`; `clean` removes the dev
folders, logs and build.

It adds `dev` commands, from root or the trusted app only, answered `ok` or `error <reason>` (`bad value` for a
`dev` line it does not know):

| Command | Effect |
|---------|--------|
| `dev lid ac <seconds>` | the lid lease in seconds awake, as the app will ask for it (1 to 86400). It counts while someone is at the console and the sender is root or that user |
| `dev lid ac off` | ends the lease |
| `dev sleep` / `dev sleep emergency` | the verified sleep now, plain or at once with the thermal reason |
| `dev thresholds test` / `normal` | Test battery limits of 30, 31 and 32 °C for both paths. Ladder L2 uses an average of 60 °C, and L1 counts as cooled below 60 and 30 °C. The guard asks at 55 °C for 60 s and sleeps at 60 °C. `normal` restores the release limits and the configured ladder L2 threshold |
| `dev sleep-refused on` / `off` | the next three sleeps count as refused by macOS, enough to make L3 possible for the guard and for a thermal trip of the ladder, whose first request is plain and doesn't count |
| `dev l3 log` / `real` | L3 logs `L3 would run /sbin/shutdown -h now (<reason>)` (the default) or runs it |

The ladder and guard log Low Power without writing it, request verified sleep, and write the L3 record. They run
the shutdown helper only with `dev l3 real`. `check.sh` checks the release binary for dev-only strings and paths,
and release and install scripts for `DEV_PROBES`. The release daemon answers a well-shaped `dev` command `error unknown command`.

## Socket `/var/run/fancurve.sock`

- The Unix stream socket has mode 0666. Everyone may read the status and use `procs`.
  Root at connect time, identified by `getpeereid`, may change settings directly. The bundled daemon also accepts
  Fan Monitor (`dev.neednerd.fanmonitor`) signed with Developer ID by team `V82MZ523W9`.
  Source installations default to root only. The optional `install.sh --trust-app APP` installs the app's code
  requirement in `/Library/Application Support/fancurve/client-requirement` (root:wheel, 0644). Ad-hoc builds
  are pinned by cdhash. Reinstalling without the option removes the pin. The bundled daemon ignores this file.
- One command per connection. Each client line is ASCII with a terminating newline, at most 256 bytes including
  the newline. A read or a request from root gets its final reply directly. For a changing request from anyone else,
  the exchange on that same socket is:
  ```text
  client  → auto
  daemon  → challenge 0123456789abcdef
  client  → response 0123456789abcdef
  daemon  → ok
  ```
  The daemon generates a fresh 16-digit lowercase hexadecimal nonce. The exact response is valid once, with no
  trailing data. The kernel's complete audit token, including pidversion, must match before the challenge and
  after the response. A worker checks the process identified by that token against the code requirement and
  verifies hardened runtime, valid code and debugger status. A client with get-task-allow, disabled library
  validation or DYLD environment injection is refused. Positive checks are cached by pid and pidversion for
  five minutes. Every non-root write still needs a fresh challenge.
- The command and response share the two seconds from accept. Signature verification and final reply each get
  up to two further seconds. A timeout ends the attempt, and a late worker result is discarded. Pending challenges
  and checks occupy one of eight slots. Socket I/O and worker completion are polled independently of fan control.
- Error reasons: `malformed` (also: bytes after the newline, or closed before it), `too long`, `timeout`,
  `unknown command`, `unknown power source`, `unknown profile`, `bad value`, `permission denied`, `max-cooling`,
  `no fans`, `no lid`, `lid off`, `lid latched`, `sleep disabled`, `no powermode`, `no high power` (since 9 Dec 2026), `internal`. Parsing is strict: words separated by one space, no leading or trailing spaces, integers in plain
  decimal without sign or leading zeros.
- Commands:

| request | effect | reply |
|---------|--------|-------|
| `profile ac <id>` / `profile battery <id>` | sets that source's profile (saved), ends manual | `ok`, or `error cannot save settings` (nothing changes) |
| `manual <percent> <seconds>` | manual mode, percent integer 0–100, seconds 0–86400 | `ok`, or `error max-cooling` during max cooling, or `error no fans` on a Mac without fans |
| `auto` | ends manual, back to the active profile | `ok` |
| `keep-awake on` / `keep-awake off` | the setting (saved) | `ok`, or `error cannot save settings` (nothing changes) |
| `quiet <seconds>` / `quiet off` | starts or renews quiet for 30–600 seconds / ends it (see Quiet during calls); not saved | `ok`, also when there was nothing to end; `error bad value` outside 30–600 |
| `energy-mode ac <n>` / `energy-mode battery <n>` / `energy-mode all <n>` | queues a user choice, 0 Automatic, 1 Low Power, 2 High Power (not on a Mac without it) | `ok pending`, `error unknown power source`, `error bad value`, `error no powermode`, `error no high power` or `error cannot save settings` |
| `lid-awake ac <30..180> [0\|1]` | enables and saves **Stay awake on power**, and supplies a lease in seconds awake. The optional fourth word reports an online external display (1) or none (0, also the default) | `ok`, `error sleep disabled`, `error lid latched`, or `error cannot save settings` |
| `lid-awake renew <30..180> [0\|1]` | renews the console user's lease and display observation without changing the saved setting. Fan Monitor sends it every 30 s for 90 s while the setting can arm or is armed | `ok` or `error lid off` |
| `lid-awake off` | disables the setting, saves it and ends the lease | `ok` or `error cannot save settings` |
| `lid-trip 80\|85\|90` | sets and saves the L2 chip-average threshold in °C | `ok` or `error cannot save settings` |
| `lid-guard on` / `lid-guard off` | enables or disables the guard, saved | `ok` or `error cannot save settings` |
| `lid-guard-answer keep` / `lid-guard-answer sleep` | answers an open question. Root or the console user only, within the usual write authorization | `ok` or `error not asking` |
| `lid-guard-display <30..180> <0\|1>` | reports no external display (0) or an online external display (1) for that many seconds awake. Root or the console user only, within the usual write authorization | `ok` |
| `purge-power-history` | purges power history and pauses recording for 60 s | `ok` (including if the ring is absent), or `error could not remove power history` |
| `procs` | the processes now, as JSON (below), on one line | `{...}` |

- `lid-awake` and `lid-trip` require a console user and a notebook with fans. `lid-guard on|off` uses the ordinary
  write authorization even when there is no console user. For `lid-guard-answer` and `lid-guard-display`, a
  non-root writer's connected UID and authenticated audit UID must both match the console user. Root acts for the
  current console session. A pending answer is dropped if that session's UID changes before the answer is applied.
  Desktops answer `no lid` to these commands. On a fanless notebook the ladder commands answer `no fans` and
  the guard commands are available.
- Only the console user's live lid lease counts, including during Fast User Switching. A new user's renewal cannot
  inherit a previous user's arming. Lease renewals leave the full-wake and fan takeover heuristics alone.
- Changes are applied at the next cycle, which the daemon starts at once after a command, but never less than 1 s
  after the previous cycle. Each cycle counts as one reading for the warm-up and for "105 °C twice". The energy
  state machine advances independently of that cadence, and each read-back updates the status. Purging power
  history takes effect during the request without starting a fan cycle.
- With a slot available, a healthy exchange budgets two seconds for the request (including the challenge
  response) and two for the reply. A write requiring signature verification has one further two-second stage.
  This gives four seconds for a read and six for an authenticated command. The app allows 4.5 and 6.5 seconds
  respectively for the entire exchange. Slow disk, SMC or scheduler activity and a saturated listen queue
  can exceed these budgets. Waiting for a running `pmset` adds no stage.
- Local clients can occupy all eight slots and the listen queue. A stalled signature check can time out other
  uncached writers. Root and cached peers can proceed whenever a slot is available. Fan cycles keep running.
- The peer token reflects the latest process to use the socket. Fan Monitor must only read, write or poll
  sockets it opened and must never read inherited stdin. Same-user software can still influence a trusted app
  through its preferences or UI automation. The release identity's positive match requires a Developer ID build.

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

The daemon serializes status into a 4096-byte buffer. The test fixture with ten fans and the optional closed-lid,
guard and shutdown fields must fit in fewer than 3300 bytes.

Version 2: everything from version 1 (see `FancurveStatus.swift`), plus:

```json
{"version": 2,
 "power_source": "ac",
 "profile": "moderate", "profile_ac": "moderate", "profile_battery": "apple",
 "energy_mode": {"ac": 0, "battery": 0, "error": null},
 "energy_high_power": {"ac": true, "battery": true},
 "manual": {"active": false, "percent": 0, "until": null},
 "keep_awake": {"enabled": true, "active": false},
 "quiet": {"active": false, "until": null, "low_power_since": null},
 "descent": {"reason": "process_busy", "process": {"pid": 812, "name": "java", "hint": "Gradle daemon", "cpu": 612}},
 "energy_override": {"ac": null, "battery": null},
 "energy_mode_pending": {"ac": 2, "battery": null},
 "keep_awake_blocked": null,
 "battery_temp": 31.5,
 "lid": {"closed": false, "causes_sleep": true, "sleep_disabled": false},
 "service": {"version": "0.1.0", "build": 1},
 "event": {"seq": 3, "type": "manual_off_max_cooling", "time": 1796209975.7}}
```

- `curve` is the active profile's curve, `null` for the Apple profile (except in Power Nap and on its way down
  after a profile change, see Profiles) and on a Mac without fans. Its object
  gains `"hold_far": 60` next to `"hold": 180`, and (new) `"step": 20`, `"step_slow": 30`, `"hold_last": 90`,
  `"busy_cpu": 150`: the numbers of the way down, see Profiles.
- `curve.rpm` and `curve.rpm_fans` (9 Dec 2026): the rpm the daemon writes for each level, on this Mac's fans (see
  Each fan's levels). `rpm` stays one list, fan 0's, as before, so an older app keeps reading it; `rpm_fans` (new,
  optional) has one list per fan, in the order of `fans`, and `null` for a fan the daemon does not drive because it
  never had plausible limits. On a 16" M1 Pro with
  `aggressive`: `"rpm":[0,2800,3500,3765,4031,-1],"rpm_fans":[[0,2800,3500,3765,4031,-1],[0,2800,3500,4300,4522,-1]]`;
  with fan 1's maximum reading 65535 since the start, `"rpm_fans":[[0,2800,3500,3765,4031,-1],null]`.
  Older daemons send no `rpm_fans` and the table's rpm in `rpm`, the same for every fan: an app that finds no
  `rpm_fans` uses `rpm` for every fan. `target_rpm` and `down_to_rpm` are fan 0's too; when fan 0 is not driven,
  `rpm`, `target_rpm` and `down_to_rpm` are the table's.
- `descent` (new; absent in daemons that come down in one jump): `null` unless the curve is driving the fans above
  Apple's level (not while warming up, in manual, quiet, max cooling or with failed sensors). Otherwise `reason`
  (`process_busy`, `process_done`, `no_process`, and since 7 Dec `chip_cool`, which carries the process as
  `process_busy` does; a client that does not know a reason reads it as `no_process`) and `process`: `null` with
  `no_process`, else `pid`, `name`, `hint`
  (as in `procs`) and `cpu` (percent of a core, all the processes with that name together) of the responsible
  process; when it has exited, of another with its name if there is one, else its last `pid`. It is there the whole
  time the fans are up, not only while a drop is pending. `name` is a process name like those of `procs`: whatever
  the app does with those before showing or sending them (Report a Problem) applies to this one too. The daemon's
  log names it as well, on its `behind the heat` lines (see Profiles): the same applies to those.
- `energy_override.<source>` is null, or a call on the source in use with `by: "quiet"`, the mode `after`
  the call, `released` (an external change released the source), and an optional user `choice`. Since 8 Dec it
  also has `mode`, the mode the call holds there (0 Automatic, 1 Low Power), absent once `released` and in older
  daemons, whose calls always held Automatic.
- `energy_high_power` (new, 9 Dec 2026; absent in older daemons): for each of `ac` and `battery`, `true` where the
  last completed read found a mode with `powermode` (Automatic, Low Power, High Power), `false` where it found one with
  only `lowpowermode` (Automatic, Low Power: no High Power on this Mac), `null` before the first read or where it found
  no mode it could read.
  It changes only with a completed read; one that fails keeps the last value. The app offers High Power only where
  this is not `false`, so with an older daemon, which does not send it, it offers all three as before (such a daemon
  reports -1 on a Mac without High Power anyway).
- `energy_mode_pending` is optional for older clients and daemons. For each of `ac` and `battery` it
  contains the latest target awaiting verification or null. `energy_mode` remains the last read-back,
  with -1 for an unknown reading. During a call the saved choice appears in the override even while
  the call's mode is confirmed. Errors are reported independently of the command acknowledgment.
- `service` (new; absent in daemons before it): `version` and `build` of the running daemon, the app's
  `CFBundleShortVersionString` and `CFBundleVersion` at the time it was built. Both come from
  `app/scripts/bundle.sh` (`VERSION`, `BUILD`), passed to the compiler as `-DFANCURVE_VERSION` and
  `-DFANCURVE_BUILD` by `install.sh` and `app/scripts/release.sh`; a daemon built without them says `"dev"` and 0. An app that finds
  `build` lower than its own (or no `service`) has an older service installed.
- `keep_awake_blocked` (new): `null`, or `"battery_low"` when the Mac would be kept awake (setting on, on battery
  or with a power source that cannot be read) but the battery is at 20 % or less or its charge cannot be read.
- `battery_temp` (new, 13 Dec 2026; optional): the battery's temperature in °C, one decimal: the hottest plausible
  reading (above 0 and below 90) of `TB0T`, `TB1T`, `TB2T` and `B0AT`. Absent on a Mac without those keys, when
  none reads a plausible value, and in older daemons. Read every 10 s; nothing acts on it yet (see The lid closed).
- `lid` (new, 13 Dec 2026; optional): absent on a Mac without a lid and in older daemons. Each field is `true`,
  `false` or `null` when it cannot be read; read every 10 s, informative only (see The lid closed).
  - `closed`: `AppleClamshellState` from the root domain, or the SMC key `MSLD` where the root domain does not
    publish it. When both read and disagree on two readings in a row it is `null`; on the first, the last value.
  - `causes_sleep`: `AppleClamshellCausesSleep`. It turns `false` with an external display, and also whenever any
    process holds a sleep mask (xnu): alone it does not mean an external display.
  - `sleep_disabled`: `SleepDisabled` in the system power settings (`pmset disablesleep`); `false` when they do not
    name it.
- `fans`: one object per fan, none on a Mac without fans. `error` is true when the daemon could not command that
  fan: a failed write, macOS not yielding it, or (every fan) an `Ftst` that cannot be read or cleared (see Fans on
  other Macs). `not_turning` (new, 9 Dec 2026; optional): `true` while the daemon holds that fan in manual and it
  does not turn (see A fan that does not turn); otherwise the key is absent, never `false`. Older daemons never write
  it, and the status of a daemon `asleep` or `stopped` never carries it, even with `Ftst` stuck and the fans held at
  their maximum: then only `fans_by` (below) says they are held. It does not change `error`,
  `reason`, `level` or `target_rpm`, which keep saying what the profile or manual mode asks for. For example
  `{"by_apple":false,"error":false,"not_turning":true}`. `no_limits` (new, 10 Dec 2026; optional): `true` when the
  fan never had plausible limits, so the daemon does not drive it, and on a Mac with `Ftst` no fan (see Each fan's
  levels); otherwise absent. It comes with `"error": true` whenever the profile would drive the fans, and with `null`
  for that fan in `rpm_fans`. For example `{"by_apple":false,"error":true,"no_limits":true}`. `by_nobody` (new, 10
  Dec 2026; optional): `true` on a fan nobody drives, with `fans_by` `nobody` (below); otherwise absent. In a fan it
  comes after `error` and before `no_limits` and `not_turning`.
- `fans_by` (new, 10 Dec 2026; optional): who has the fans while the daemon does not drive the ones its profile,
  manual mode or max cooling hand it. It is what the daemon decided, never worked out from `error` and the SMC's
  modes: a client cannot tell from those whether the Mac has `Ftst`, a raw mode 3 from a 0, or a read that failed.
  Absent while the daemon drives them and in older daemons, which never write it: a client that finds no `fans_by`
  goes by `fans` and `reason`, as before. `limits` and `macos` are also absent when the daemon is not asked to drive
  the fans (the Apple profile, level 0, quiet); `max_held` and `nobody` are not: they hold whatever the profile, manual
  mode or quiet ask. A value it does not know reads as absent. Right after `fans`, one of:
  - `limits`: a fan never had plausible limits (see Each fan's levels), so the daemon drives no fan: with `Ftst`
    while any fan lacks them, every fan staying with Apple (see Fans on other Macs, All the fans or none), and with or
    without it when no fan has any. Those fans have `no_limits`. At max cooling and with failed readings too.
  - `macos`: macOS does not give the fans up, and they stay with it (see When macOS does not yield).
    `fans_by_until` (optional) is the Unix time the 10-minute pause ends, absent when an accepted command has just
    ended it. Never at max cooling or with failed readings, which take no pause.
  - `max_held`: `Ftst` cannot be cleared, so the daemon holds every fan in manual at its maximum, whatever the
    profile, manual mode or quiet ask (a fan macOS still holds, raw mode 3, is left to it). Also `asleep` and in the
    status a daemon `stopped` in that state leaves.
  - `nobody`: the same, and a fan cannot be held at its maximum: nobody drives it, and it has `"by_nobody": true`.
    A cooling failure: a client never shows it as the fans being with Apple.

  `limits` and `macos` are written only while `running`. On a Mac without `Ftst` a fan without plausible limits
  stays with Apple alone while the others are driven: its own `no_limits` says so, and `fans_by` is absent; when no
  fan has plausible limits none is driven, and `fans_by` is `limits`. A status no daemon is writing any more (a
  `stopped` one, or the `running` or `asleep` one of a daemon that died without stopping) with `max_held` or `nobody`
  says only that the daemon left the fans held when it wrote it: a client must confirm it with the SMC (each fan's mode
  and `Ftst`) before showing it, as what the fans do now is what the SMC reads. For
  example `"fans":[{"by_apple":false,"error":true},{"by_apple":false,"error":true}],"fans_by":"macos",`
  `"fans_by_until":1796900000.0`.
- `down_hold` (next to `down_in` and `down_to_rpm`): the wait in seconds that applies now to the pending step
  down (180, 90, 60, 30, 20 or 0, see Profiles); `null` when nothing is pending. `down_in` counts from the request
  or from the previous step, whichever is later, and stays at 0 while only the current reading holds the level.
  `down_to_rpm` is the rpm of the next level down on fan 0, one level, not of the level the average calls for.
- `reason`, `level`, `curve_level`, `target_rpm` by state:

| state | `reason` | `level` | `curve_level` | `target_rpm` |
|-------|----------|---------|---------------|--------------|
| curve profile | `curve` | the curve's level | the same | the level's rpm on fan 0 (0 Apple, -1 max) |
| manual | `manual` | the curve's level as computed, for information (0 with an Apple profile) | the same | fan 0's manual rpm |
| Apple profile | `apple` | 0 | 0 | 0; `curve`, `down_in`, `down_to_rpm`, `down_hold` are `null` |
| Apple profile, on the way down after a profile change or in Power Nap | `curve` | the moderate curve's level | the same | the level's rpm on fan 0 |
| quiet, with a curve profile or over manual | `quiet` | 0 | the curve's level as computed (0 with an Apple profile) | 0; `down_in`, `down_to_rpm`, `down_hold` are `null` |
| failed sensors (any profile, manual, quiet) | `sensors` | one past the top (6) | as computed (0 with an Apple profile) | -1 |
| max cooling (any profile, manual, quiet) | `emergency` (the v1 name; only the UI says "Max cooling") | one past the top (6) | as computed (0 with an Apple profile) | -1 |

- `energy_mode.ac` / `.battery`: the `powermode` read from `pmset -g custom` (0, 1, 2), or on a source without it the
  `lowpowermode` (0, 1, the same numbers; see Energy mode chosen by the user); -1 = that power source is not there, has
  neither line or could not be read. Read again every minute, and at once when macOS announces a change (see Energy mode
  changed outside fancurve). `energy_mode.error`: `null`, or a short English string:
  `powermode <n> not in effect on ac|battery` (pmset refused it, or something else changed it back),
  `no powermode for ac|battery`, `no high power on ac|battery` (9 Dec 2026: High Power asked for where there is none,
  planned as Automatic; see Energy mode chosen by the user), `pmset -g custom failed`, `pmset failed`, `pmset timed
  out`, `cannot save settings`.
- `dark` (new, boolean): Power Nap, see Profiles. The table above describes the fully awake Mac; while `dark` is
  true the Apple-profile and manual rows do not apply.
- `manual.until`: Unix time when the timer ends, `null` = until switched back.
- `quiet` (new; absent in daemons that do not know the command, which is how the app tells): `active`, and `until`,
  the Unix time the lease runs out unless renewed (`null` when not active). With an Apple profile and no manual
  `reason` stays `apple`; with failed sensors or max cooling it is `sensors` / `emergency` and `quiet.active` stays
  true; while `dark` the table's quiet row does not apply. `low_power_since` (8 Dec; absent in older daemons): the
  Unix time quiet's Low Power step started (see Quiet during calls), `null` when it is not on, when quiet is not
  active, or when the source in use was released.
- `event`: the last event; `seq` increases by one per event (0 = none yet: then `type` is `""` and `time` 0). The
  app notifies once per new `seq` of type `manual_off_max_cooling`. Other types: `profile`, `manual_on`,
  `manual_off`, `max_cooling_on`, `max_cooling_off`, `sleep`, `wake`, `quiet_on`, `quiet_off`.
  - `wake` follows every `sleep`. A CPU-on return without a measurable clock gap, a resume after the 10 s check
    or the 60 s timeout sets the `wake` arg in `events.ring` to 1 (no sleep observed).
    A sleep found only by the clocks has no known start time.
    It leaves a gap in temperature history and a log line, with no synthetic event pair.
  - Order: every event is written to `events.ring` before the status file that shows it. When `seq` jumps by more
    than one, the missing events are in the ring.
  - `seq` continues across restarts: at start it resumes from the largest `seq` in `events.ring`, and the status
    shows that event again. It restarts from 0 only when the ring is missing or invalid.
  - `profile` is raised when the active profile changes, by a command or because the power source changed (arg =
    the new profile); not when the other source's profile is set.
  - `max_cooling_on` / `max_cooling_off` are raised with every profile and from manual (the Apple profiles had no
    max cooling of their own until 5 Dec). When max cooling ends manual, `max_cooling_on` comes first and
    `manual_off_max_cooling` right after, in the same cycle.

- `lid_awake` (optional, fan-equipped notebooks): `enabled`, `armed`, `regime`, `level` (0–3), `latched`, `threshold`
  (°C), `trip` (`{ "reason": "<code>", "time": <unix seconds> }`, or null at level 0) and `blocked` (`sleep_disabled`,
  `battery_reading`, `assertion_failed` or null). Optional `slept_at`, `woke_at` and `slept_for_heat` describe the
  latest confirmed L2 sleep in this daemon run: when it began, when the wake that ended it came (Unix seconds, a
  DarkWake included) and whether it was for heat, also when the Mac got hot after another trip had already asked for
  sleep. An older daemon sends no `woke_at`. Overview and the notification count 15 minutes from `woke_at` (from
  `slept_at` when an older daemon doesn't send it).
- `last_shutdown` (optional): `{ "time": <unix seconds>, "reason": "<code>" }` from the last durable L3 record.
  It records the request, regardless of whether macOS completed the shutdown.
- `lid_guard` (optional, notebooks with a lid): `enabled`, `state` (`idle`, `asking`, `low_power`, `sleep`,
  `shutdown`), `asking_since` (Unix seconds, or null when the question has closed), `held` and `sleep_disabled`.
  `held` indicates a **Keep Awake** answer for this lid closure. `acted` is null until the first intervention in
  this daemon run. It then keeps the latest intervention even after opening, as
  `{"action":"low_power","reason":"average","low_power":true,"time":1800000000,"woke_at":null}`.
  Actions are `low_power`, `sleep` and `shutdown`. Reasons are `average`, `battery`, `battery_rising`,
  `max_cooling` and `answer`. `low_power` means the daemon confirmed a Low Power change in that episode.
  For a confirmed sleep, `woke_at` is the Unix time of the wake, including DarkWake. The three guard commands
  return `error no lid` on a desktop. With an older daemon that omits the object, the app shows that the service
  needs an update.
- Fan control's `reason: "lid"` is the maximum requested by either closed-lid safeguard, separate from Max cooling.
  The selected profile stays in `profile`. The effective closed-lid curve is in `curve`.

## History `/var/db/fancurve/` (root, readable by everyone)

Fixed-size ring files, so they never grow: written in place, one record at a time.

Common header, 32 bytes, little endian: `char magic[4]`, `uint32 version` (1), `uint32 record_size`,
`uint32 capacity`, `uint32 next` (index the next record goes to), `uint32 count` (records written, at most
capacity), 8 bytes reserved. Records follow, `capacity × record_size` bytes. A reader orders them by time and skips
records with `time == 0` or times out of order (a record caught mid-write).

- `temps-5s.ring`, magic `FT5S`, 17,280 records (24 h at one per cycle, 5 s; it was 720, 1 h) and
  `temps-1m.ring`, magic `FT1M`, 10,080 records (7 days, one per minute). Record, 48 bytes:
  `double time` (Unix, end of the interval), `float avg`, `float reading_min`, `float reading_max`,
  `float rpm[2]` (mean actual rpm of fans 0 and 1; the others are in `fans-*.ring`), `float target_rpm` (-1 max,
  0 Apple), `uint8 level`,
  `uint8 profile` (stable history ID in the profile table above), `uint8 flags` (bit 0 manual, bit 1 max cooling, bit 2
  keep-awake active, bit 3 sensors failed, bit 4 Power Nap: the status `dark`), `uint8 level_max`, 12 bytes
  reserved. Sleep shows as a gap: no records.
  - A reader takes the capacity from the header, never from the file name. At start a `temps-5s.ring` with a
    smaller capacity is carried over: the new ring, with the old records first, oldest first, is written to
    `temps-5s.ring.tmp` next to it, synced to disk and renamed over the old file only when it is whole (it used to
    be rewritten in place, and a daemon that died in the middle lost the old hour). The old file is never written
    to, so a reader finds either the old ring or the new one, and may find the file replaced: another inode.
    - A daemon stopped or killed in the middle leaves the old file as it was: the next start carries it over.
    - An error that says nothing about the file (no memory, a read that fails, a full disk) leaves it too (it used
      to empty it): that history stops, the log says `migration failed`, and the carry-over is tried again every
      minute. The same holds for any ring whose header cannot be read at start.
    - Only a file that is not such a ring (another magic, version or record size, a size that does not match its
      header, counters out of range) is recreated empty, as before.
    - The temporary file is created anew (`O_EXCL`, `O_NOFOLLOW`, 0644) after removing whatever has its name.
  - `level_max` (new): the highest `level` of the interval, for a minute that touched the maximum and ended lower.
    Records written by older daemons have 0 there, and bit 4 clear: a reader uses the larger of `level` and
    `level_max`.
  - `level` is the status `level` (6 = max for safety); `target_rpm` is fan 0's: in manual its manual rpm, on the
    curve its level's rpm (since 9 Dec 2026 on its own maximum, see Each fan's levels; older records have the
    table's rpm). During quiet
    `level` and `target_rpm` are 0 and bit 0 is clear, also over a suspended manual.
  - A 5 s record covers the cycles of that interval (one, or five while warming up); a 1 min record covers the
    minute: `avg` and `rpm` are means, `reading_min`/`reading_max` the extremes, `target_rpm`, `level` and `profile`
    the last ones, `flags` the union. While warming up `avg` is the mean of the readings so far.
  - With no valid reading in the interval `reading_min` and `reading_max` are 0 (bit 3 is set); `avg` is 0 only if
    there has never been one; an unreadable fan gives rpm 0, and so does a fan the Mac does not have.
- `fans-5s.ring`, magic `FF5S`, 17,280 records, and `fans-1m.ring`, magic `FF1M`, 10,080 records (new): only on
  Macs with more than two fans, where they do not exist otherwise. Record, 48 bytes: `double time`, `float rpm[10]`
  (mean actual rpm of fans 0 to 9; 0 for a fan the Mac does not have or that could not be read). One record for
  each record of the `temps` ring of the same span, written right after it with the same `time`: a reader joins
  them by time. `rpm[0]` and `rpm[1]` equal the ones in the temps record. The temps rings are unchanged.
- `events.ring`, magic `FTEV`, 4,096 records of 16 bytes: `double time`, `uint32 seq`, `uint16 type`
  (0 profile, 1 manual_on, 2 manual_off, 3 manual_off_max_cooling, 4 max_cooling_on, 5 max_cooling_off, 6 sleep,
  7 wake, 8 quiet_on, 9 quiet_off), `uint16 arg` (profile index for 0, percent for 1, 1 for a 9 whose lease ran
  out, 1 for a 7 with no sleep observed).
- `procs-1m.ring`, magic `FTP1`, 10,080 records, one per minute. Record, 400 bytes: `double time`,
  `float other_watts` (everything outside the top 8), `float total_watts`, then 8 entries of 48 bytes:
  `char name[32]` (NUL-terminated: process name, plus " (hint)" when there is one; short-lived processes with the
  same name are summed), `float watts` (mean over the minute), `float cpu`, `float memory_mb`, `uint16 count`
  (distinct pids in the minute), `uint16 reserved`. Unused entries have `name[0] == 0`. Names are printable ASCII
  (other bytes become `?`), at most 31 characters; `cpu` and `memory_mb` (MiB) are means over the minute.

- `power-1m.ring`, magic `FP1M`, 10,080 records of 32 bytes (322,592 bytes including the header).
  Record, little endian:

  | Offset | Type | Field |
  |---:|---|---|
  | 0 | `double` | Unix timestamp of the end of the minute |
  | 8 | `float` | Delivered charger power in W. On battery, 0. |
  | 12 | `float` | Mac draw in W |
  | 16 | `float` | Signed battery power in W. Positive when charging. |
  | 20 | `float` | Negotiated charger rating in W |
  | 24 | `uint8` | Battery percent (0–100), or 255 when missing |
  | 25 | `uint8` | 0 on battery, 1 on external power, 255 when unknown |
  | 26 | 6 bytes | Reserved, zero |

  Missing floats are IEEE 754 quiet NaNs. The lid and battery temperature poll provides the cadence (about every
  10 s). Each UTC minute contains the mean of each available power for the final power source of that minute,
  plus the last charge, rating and plug state. An unreadable field breaks its own trace. Raw powers outside
  ±500 W are unavailable. Two known powers can supply the missing third, up to ±1,000 W.
  Sleep and DarkWake produce no records. A minute interrupted by sleep also leaves a gap. A backward clock
  step under 3 seconds keeps the current minute's samples and does not produce a log entry. At 3 seconds or
  more, the daemon resets the pending minute, logs the step and keeps the records already written. The
  reader uses newer writes for overlapping times and breaks traces at the clock step. Retention is
  10,080 recorded minutes, or seven days of continuous sampling. Recording begins when the daemon can read
  AppleSmartBattery power telemetry. Desktops have no file. The writer opens only an owner-controlled
  directory and a regular file with one link.
  Invalid headers or records, files of the wrong size and linked entries are replaced by renaming a new empty ring.
  Before unregistering on explicit Remove, the app asks the running daemon to delete the ring and any leftover
  `power-1m.ring.tmp`. Update and Repair retain the history.

Sizes excluding power history: about 830 KB + 480 KB + 64 KB + 4 MB, fixed; with more than two fans, 830 KB + 480 KB more.

## Settings `/Library/Application Support/fancurve/settings`

The root-owned file contains `profile_ac`, `profile_battery`, `keep_awake` (0 or 1), the closed-lid fields and four
energy fields per source (`ac` and `battery`). It is replaced atomically and the file and directory are synced before a write to macOS.

| Key | Meaning |
|-----|---------|
| `lid_awake` | 0 by default, 1 once enabled. A lease is still required. L3 saves 0. |
| `lid_trip` | 80, 85 or 90 °C. Defaults to 90. |
| `lid_saved_powermode_ac` | AC power mode observed before L1 changed it (0–2), or -1. Cleared after successful restoration. |
| `lid_guard` | 0 or 1. Defaults to 1, including on upgrade from a file without this key. |
| `lid_guard_saved_powermode_<source>` | Mode observed before the guard changed it (0–2), or -1. One slot each for AC and battery, cleared after restoration. |
| `user_powermode_<source>` | User choice (0, 1, 2), or -1 when none is recorded. A 2 stays on a source without High Power and is planned there as Automatic (see Energy mode chosen by the user); `uninstall.sh` puts Automatic there too. |
| `pending_powermode_<source>` | 1 until the queued user command is confirmed, otherwise 0. A confirmed choice may be changed directly in macOS. |
| `saved_powermode_<source>` | Mode observed before a quiet call changed it, or -1. Cleared after successful restoration or external release. |
| `call_powermode_<source>` | Mode the call holds on a source whose mode it saved (0 or 1), or -1. Written before pmset runs, cleared with the saved mode; missing in older files, which reads as -1. |

Legacy `profile_<source>=low-power` and `high-power` migrate to `apple`. The corresponding user mode becomes
1 or 2 unless an explicit 0, 1 or 2 already exists, in which case that choice wins. The old saved mode for that
source is discarded. Key order is immaterial. The conversion updates the settings file and issues no hardware
write of its own. An explicitly queued choice that differs from macOS is applied through normal reconciliation.
The old `released_powermode_*` keys are ignored. Both retired profile IDs are rejected as `unknown profile` on
the socket. Missing or invalid settings use defaults, and unknown keys are ignored.
