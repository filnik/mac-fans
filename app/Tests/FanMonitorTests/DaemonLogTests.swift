import Foundation
import Testing
@testable import FanMonitor

/// One line of each message fancurve writes to its log, as fancurve.c formats them.
private let daemonLines = [
    "06/12 09:00:00 --log with another file ignored: as root the log is /var/log/fancurve.log",
    "06/12 09:00:00 AppleSMC cannot be opened",
    "06/12 09:00:00 fan count not readable",
    "06/12 09:00:00 a fancurve is already running (the service or a copy started by hand): exiting",
    "06/12 09:00:01 history temps-5s.ring: open failed (Permission denied), retrying every minute",
    "06/12 09:00:01 history fans-1m.ring: migration failed (No space left on device), retrying every minute",
    "06/12 09:00:01 history temps-5s.ring: now holds 17280 records, the 720 it had are kept",
    "06/12 09:01:01 history procs-1m.ring: back to normal",
    "06/12 09:00:01 the requirement for Fan Monitor cannot be read: only root can send commands",
    "06/12 09:00:01 /Library/Application Support/fancurve/client-requirement ignored: it must be a file that only root can write",
    "06/12 09:00:01 /Library/Application Support/fancurve/client-requirement ignored: it is not a code requirement",
    "06/12 09:00:01 commands enabled for the pinned client",
    "06/12 09:00:01 the signature checks cannot start: only root can send commands",
    "06/12 09:00:01 socket /var/run/fancurve.sock cannot be opened (Address already in use): the Fan Monitor app will not be able to send commands",
    "06/12 09:00:01 fancurve 0.1.0 (build 1)",
    "06/12 09:00:01 fancurve dev (build 0)",
    "06/12 09:00:01 start: 2 fans, 138 chip sensors",
    "06/12 09:00:01 start: 0 fans, 97 chip sensors (scan incomplete, retrying every minute); sleep notifications unavailable: handing the fans back before launchd retries",
    "06/12 09:00:01 SMC: mode in F0md (now 0), without Ftst: direct manual; live sensors 138 of 138 (off 0, faulty 0)",
    "06/12 09:00:01 SMC: mode in F0Md (now 3), with Ftst: macOS holds the fans, unlocked with Ftst; live sensors 61 of 70 (off 9, faulty 0)",
    "06/12 09:00:01 SMC: mode in F0Md (now -1), Ftst NOT readable: handled as if it were 1; live sensors 61 of 70 (off 9, faulty 0)",
    "06/12 09:00:01 SMC: no fans (FNum missing or 0): sensors, history and processes only; live sensors 40 of 44 (off 4, faulty 0)",
    "06/12 09:00:01 SMC: fan mode key not found (neither F0md nor F0Md): fans stay with Apple; live sensors 40 of 44 (off 4, faulty 0)",
    "06/12 09:00:01 start: Ftst is not 0 and the fans are in manual at maximum: holding them there until Ftst clears",
    "06/12 09:00:01 start: System Capabilities 9, graphics off: Power Nap rules until the full wake",
    "06/12 09:00:02 profile moderate (charger)",
    "06/12 09:00:02 profile apple (battery)",
    "06/12 09:00:06 average pending, reading 61.2 °C (TVD0) -> automatic, rpm 0/0",
    "06/12 09:00:26 average 91.5 °C, reading 92.0 °C (TCMb) -> maximum (heavy load), rpm 5336/5782 (written)",
    "06/12 09:05:30 average 71.5 °C, sensors unreadable -> maximum (sensors unreadable), rpm -1/-1/2500",
    "06/12 09:05:35 average 106.0 °C, reading 107.2 °C (Tp0D) -> maximum (emergency), rpm 5336/5782 (written)",
    "26/12 21:05:35 average 91.7 °C, reading 103.1 °C (Tp0D) -> maximum (closed lid), rpm 5336/5782 (written)",
    "06/12 09:06:00 average 55.0 °C, reading 56.0 °C (TVD0) -> automatic (profile apple), rpm 1350/1352 (Apple keeps them higher: they stay with Apple)",
    // (9 Dec 2026) each fan's level on its own limits, "-" for a fan fancurve does not drive; the limits as read
    "06/12 09:06:05 average 77.4 °C, reading 78.1 °C (TCMb) -> 3765/4300 rpm, rpm 3771/4296 (written)",
    "06/12 09:06:10 average 77.4 °C, reading 78.1 °C (TCMb) -> 3765/- rpm, rpm 3771/0 (written)",
    "06/12 09:00:01 fan 0: 1499 to 4296 rpm: its curve levels run from 2500 to 4148 rpm",
    "06/12 09:00:01 fan 1: limits 1499 to nan rpm look wrong: fancurve does not drive it until they are right",
    "06/12 09:01:01 fan 1: limits 1499 to 65535 rpm look wrong: it keeps 1499 to 4744 rpm, the last good ones",
    "06/12 09:02:01 fan 1: limits not readable: it keeps 1499 to 4744 rpm, the last good ones",
    "06/12 09:03:01 fan 1: limits not readable: fancurve does not drive it until they are",
    // (10 Dec 2026) the wrong ones at most once an hour, with the count; a limit as large as a float gets (1e30, 3.4e38)
    "06/12 10:03:01 fan 1: limits 1499 to 1000000015047466219876688855040 rpm look wrong: it keeps 1499 to 4744 rpm, the last good ones (4 more times in the last 60 min)",
    "06/12 10:04:01 fan 1: limits 1499 to 340282346638528859811704183484516925440 rpm look wrong: fancurve does not drive it until they are right",
    "06/12 10:05:01 fan 1: limits not readable: it keeps 1499 to 4744 rpm, the last good ones (2 more times in the last 61 min)",
    "06/12 10:06:01 fan 1: limits not readable: fancurve does not drive it until they are (1 more times in the last 60 min)",
    // (10 Dec 2026) with Ftst, a fan without plausible limits keeps them all with Apple
    "06/12 10:07:01 fans stay with Apple: fan 1 has no plausible limits, and with Ftst fancurve drives all of them or none",
    "06/12 10:07:01 average 83.0 °C, reading 83.0 °C (Te05) -> 4000/- rpm, rpm 0/0 (a fan has no plausible limits: with Ftst they all stay with Apple)",
    "06/12 10:07:01 average 90.7 °C, reading 109.0 °C (Te05) -> maximum (emergency), rpm 0/0 (a fan has no plausible limits: with Ftst they all stay with Apple)",
    "06/12 10:08:01 every fan has plausible limits now: fancurve drives the fans",
    "06/12 09:06:05 average 75.0 °C, reading 76.0 °C (TVD0) -> manual at 60 %, rpm 3700/3900 (written) (waiting for macOS to give them up)",
    "06/12 09:06:10 average 80.0 °C, reading 81.0 °C (TVD0) -> 3200 rpm, rpm 3201/3190 (macOS does not give them up: they stay with Apple) (Power Nap: moderate curve)",
    "06/12 09:06:15 average 80.0 °C, reading 81.0 °C (TVD0) -> automatic, rpm 3201/3190 (Power Nap: manual suspended) (quiet: manual suspended)",
    "06/12 09:06:20 average 80.0 °C, reading 81.0 °C (TVD0) -> automatic, rpm 3201/3190 (quiet: curve suspended)",
    "06/12 09:06:25 average 80.0 °C, reading 81.0 °C (TVD0) -> 4000 rpm, rpm 4012/3994 (the process behind the heat is still at work: holding)",
    "06/12 09:06:30 average 70.0 °C, reading 71.0 °C (TVD0) -> 3200 rpm, rpm 4012/3994 (the process behind the heat is done: coming down)",
    "06/12 09:06:35 average 56.0 °C, reading 55.0 °C (TVD0) -> 4300 rpm, rpm 5000/5000 (written) (the process behind the heat is still at work, but the chip is cool: coming down)",
    "06/12 09:06:40 average 80.0 °C, reading 81.0 °C (TVD0) -> 3200 rpm, rpm 4012/3994 (written) (profile apple: coming down one level at a time before the fans go back to Apple) (the process behind the heat is still at work: holding)",
    "06/12 09:07:00 cannot write /Library/Application Support/fancurve/settings (Read-only file system): after a restart the previous settings come back",
    "06/12 09:07:00 cannot write /var/run/fancurve.json (No space left on device): the Fan Monitor app will not see the state",
    "06/12 09:07:01 live sensors dropped to 12 (were 138): the SMC gives 0 on sensors that used to answer, reading not valid",
    "06/12 09:07:06 live sensors back to 138 (reference 138)",
    "06/12 09:07:10 fan 1 is NOT held at maximum and Ftst cannot be cleared: NOBODY drives it (now on automatic, for 60 s). Retrying every cycle; if it lasts, restart the Mac",
    "06/12 09:07:15 fan 1: held at maximum again",
    "06/12 09:07:20 Ftst does NOT return to 0: macOS does not take the fans back. Holding them in manual at maximum and retrying Ftst every cycle",
    "06/12 09:07:25 Ftst back to 0: fans to Apple",
    "06/12 09:07:30 macOS holds the fans: requesting unlock (Ftst to 1) and retrying for 30 s",
    "06/12 09:07:30 cannot write Ftst",
    "06/12 09:08:00 macOS does not give up the fans: they stay with Apple, retrying in 10 minutes",
    "06/12 09:08:00 macOS does not give up the fans: they stay with Apple, retrying in 10 minutes (could NOT give them all back)",
    "06/12 09:08:05 macOS does not give up the fans and they are needed at maximum: no pause, retrying every cycle",
    "06/12 09:08:10 cannot keep the Mac awake (assertion refused)",
    "06/12 09:08:10 chip hot: keeping the Mac awake",
    "06/12 09:11:10 no longer keeping the Mac awake",
    "06/12 09:12:00 power mode (ac): changed outside fancurve to powermode 1: left as it is",
    "06/12 09:12:01 power mode (battery): powermode 2, was 0",
    "06/12 09:12:02 power mode: powermode 2 not in effect on ac",
    "06/12 09:12:02 power mode: no powermode for battery",
    "06/12 09:12:02 power mode: pmset -g custom failed",
    "06/12 09:12:02 power mode: pmset timed out",
    "06/12 09:12:02 power mode: cannot save settings",
    "28/12 09:00:01 power mode: macOS does not announce its changes (error 9): read once a minute",
    // (9 Dec 2026) the kind of Mac, at the first read and when it changes, and a High Power it has not: Automatic instead
    "09/12 09:00:02 power mode (ac): this Mac has no High Power: lowpowermode, Automatic or Low Power",
    "09/12 09:00:02 power mode (battery): this Mac has High Power: powermode, Automatic, Low Power or High Power",
    "09/12 09:00:02 power mode: no high power on ac",
    "09/12 09:00:02 power mode (ac) at start: macOS has powermode 0: powermode 2 (High Power) is not on this Mac: Automatic in its place, in effect",
    "09/12 09:00:02 power mode (battery) at start: macOS has powermode 1: powermode 2 (High Power) is not on this Mac: writing Automatic in its place",
    "06/12 09:13:02 power mode: back to normal after 3 passes with errors in 121 s",
    "06/12 09:14:00 idle sleep refused: Ftst cannot be cleared and a fan is NOT held at maximum",
    "06/12 10:14:00 idle sleep refused: Ftst cannot be cleared and a fan is NOT held at maximum (58 more times in the last 60 min)",
    "06/12 09:15:00 the Mac is going to sleep: fans to Apple",
    "06/12 09:15:00 the Mac is going to sleep with Ftst at 1 and a fan NOT held at maximum: NOBODY drives it until wake",
    "06/12 09:15:00 the Mac is going to sleep: Ftst cannot be cleared, fans left in manual at maximum",
    "06/12 09:15:00 the Mac is going to sleep: could NOT give all the fans back to Apple",
    "06/12 10:15:00 full wake: System Capabilities 15, graphics on at the notification",
    "06/12 10:15:00 full wake (control had already resumed): System Capabilities 9, graphics off at the notification",
    "06/12 10:15:00 woke after 3600 s of sleep: Power Nap rules until the full wake (System Capabilities 9, graphics off)",
    "06/12 10:16:00 the announced sleep did not arrive: Power Nap rules until the full wake (System Capabilities not readable)",
    "06/12 10:17:00 chip sensors: 138",
    "06/12 10:17:00 chip sensors: 97 (scan still incomplete)",
    "06/12 10:17:00 fans found: 2",
    "06/12 10:18:00 quiet ended: nobody renewed it, everything goes back as it was",
    "06/12 10:18:00 quiet ended: everything goes back as it was",
    "06/12 10:18:00 quiet for a call: fans to Apple and automatic power mode, until the app renews it",
    "08/12 10:01:12 quiet for a call: fans to Apple and power mode no higher than Automatic, for 150 s unless the app renews it",
    "08/12 10:01:12 quiet: power mode (ac) from High Power to Automatic until quiet ends",
    "08/12 10:09:40 quiet: power mode (battery) from Automatic to Low Power until quiet ends",
    "08/12 10:20:00 quiet: power mode (ac) from Automatic to Low Power, the choice made in the app",
    "08/12 10:42:03 quiet: power mode (ac) back to High Power, the mode before quiet",
    "08/12 10:42:03 quiet: power mode (ac) back to Automatic, the choice made meanwhile",
    "08/12 10:09:40 quiet: average 90.4 °C (90 °C or more): Low Power until quiet ends",
    "08/12 10:09:40 quiet: reading 100.2 °C (Tp0D, 100 °C or more): Low Power until quiet ends",
    "08/12 10:00:02 power mode (ac) at start: macOS has powermode 1: a call is on: Low Power until it ends",
    "08/12 10:00:02 power mode (ac) at start: macOS has powermode 0: a call is on: Low Power, the choice made in the app, until it ends",
    "06/12 10:19:00 manual ended: time ran out",
    "06/12 10:19:00 manual off: chip at 106 °C, fans at maximum",
    "06/12 10:19:00 manual off: a profile was chosen",
    "06/12 10:19:00 manual off",
    "06/12 10:19:00 manual at 60 % for 900 s",
    "06/12 10:19:00 manual at 100 % until you turn it off",
    "06/12 10:20:00 fans to Apple: unlock removed (Ftst to 0)",
    "06/12 10:20:00 fan 0: write failed, now in MANUAL",
    "06/12 10:20:05 fan 0: no longer in error, now in MANUAL",
    "06/12 10:20:10 with Ftst at 1 a fan does not take the target, or its mode cannot be read or set: giving all of them back to Apple (Ftst to 0) and retrying",
    "06/12 10:21:00 the SMC has not answered for a minute: reopening the connection",
    "06/12 10:21:00 AppleSMC cannot be reopened: exiting, launchd restarts me",
    "06/12 10:22:00 battery at 18 %: not keeping the Mac awake on battery",
    "06/12 10:23:00 profile for the battery: apple",
    "06/12 10:23:00 profile for the charger: apple",
    "06/12 10:23:00 keeping the Mac awake while hot: on",
    "06/12 10:23:00 keeping the Mac awake while hot: off",
    "06/12 10:23:00 power mode chosen for both sources: powermode 0",
    "06/12 10:23:00 power mode chosen for the battery: powermode 1",
    "06/12 10:24:00 fan 1: could NOT put it back on automatic, now in an unreadable state",
    "06/12 10:24:00 Ftst stayed at 1: fans left in manual at maximum. If I do not start again, reboot the Mac",
    "06/12 10:24:00 Ftst stayed at 1 and fan 1 is NOT at maximum: NOBODY drives it. Reboot the Mac",
    "06/12 10:24:00 stopped: fans on automatic",
    "06/12 10:24:00 stopped with errors: check with 'fans'",
    "06/12 10:24:00 stopped in quiet: restoring the previous power mode",
    "06/12 10:24:00 stopped: restoring the power mode found before",
    // 6 Dec, log audit: the open checks on a real Mac (T01, E01, E02, the caps of the two files) and the repeats
    "06/12 09:00:01 start: System Capabilities 15, graphics on: full wake rules",
    "06/12 09:00:01 start: System Capabilities not readable: Power Nap rules until the full wake",
    "06/12 10:15:01 System Capabilities 15, graphics on, 1.5 s after the full-wake notification",
    "06/12 09:00:03 System Capabilities 15, graphics on, 0.3 s after the start",
    "06/12 09:02:01 System Capabilities still 9, graphics off 120 s after the start",
    "06/12 10:17:01 System Capabilities still not readable 120 s after the full-wake notification",
    "06/12 09:03:00 Power Nap rules end: a command from the app (System Capabilities 15, graphics on)",
    "06/12 09:00:00 fancurve.err was 1048577 bytes: it is now fancurve.err.old and a new one starts",
    "06/12 09:00:00 fancurve.err was 1048577 bytes and could not become fancurve.err.old (Is a directory): emptied",
    "06/12 09:00:00 fancurve.log was 52428801 bytes: it is now fancurve.log.old and a new one starts",
    "06/12 09:00:00 fancurve.log was 52428801 bytes and could not become fancurve.log.old (Permission denied): emptied",
    "06/12 09:12:00 power mode (ac): pmset timed out writing powermode 2 (attempt 1): tried again at the next read, in 55 s",
    "06/12 09:17:00 power mode (ac): powermode 2 in effect after 6 attempts (5 timed out) in 300 s",
    "06/12 09:17:00 power mode (ac): stopped writing powermode 2 after 4 attempts (4 timed out) in 181 s: powermode 1 is wanted now",
    "06/12 09:17:00 power mode (battery): stopped writing powermode 1 after 2 attempts (1 timed out) in 60 s: macOS refused it",
    "06/12 09:17:00 power mode (ac): stopped writing powermode 2 after 3 attempts (3 timed out) in 120 s: macOS already has the mode wanted now (powermode 0)",
    "06/12 09:00:02 power mode (ac) at start: macOS has powermode 1: adopted as the choice: a call had saved powermode 2, and macOS has neither it nor Automatic",
    "06/12 09:00:02 power mode (ac) at start: macOS has powermode 2: adopted as the choice: changed in System Settings while fancurve was stopped (the choice was powermode 1)",
    "06/12 09:00:02 power mode (battery) at start: macOS has powermode 0: a call is on: Automatic until it ends",
    "06/12 09:00:02 power mode (ac) at start: macOS has powermode 2: the choice, in effect",
    "06/12 09:00:02 power mode (battery) at start: macOS has powermode 0: no choice made: left as it is",
    "06/12 09:00:02 power mode (ac) at start: macOS has powermode 0: the choice powermode 2 was not confirmed before the stop: writing it",
    "06/12 09:00:02 power mode (ac) at start: macOS has powermode 0: putting back powermode 2, saved before a call",
    "06/12 09:00:02 power mode (ac) at start: macOS has powermode 1: writing powermode 0",
    "06/12 09:08:00 macOS does not give up the fans: they stay with Apple, retrying in 10 minutes (5 more times in the last 60 min)",
    "06/12 09:08:00 macOS does not give up the fans: they stay with Apple, retrying in 10 minutes (could NOT give them all back) (2 more times in the last 20 min)",
    "06/12 09:38:00 macOS kept the fans 3 times in a row over 31 min: now they are not needed",
    "06/12 09:38:00 macOS kept the fans 7 times in a row over 65 min: now they are driven",
    "06/12 10:20:10 with Ftst at 1 a fan does not take the target, or its mode cannot be read or set: giving all of them back to Apple (Ftst to 0) and retrying (40 more times in the last 60 min)",
    "06/12 15:00:00 idle sleep allowed again; requests refused: 3 in 12 min",
    "06/12 09:08:00 /Library/Application Support/fancurve/settings written again",
    "06/12 09:08:00 /var/run/fancurve.json written again after 35 s",
    // (9 Dec 2026) a fan in manual that does not turn, and the end of it
    "09/12 12:48:14 fan 0 is not turning: 0 rpm for 10 s in manual at 4296 rpm: its target goes to its maximum, 4296 rpm, until it turns",
    "09/12 13:01:02 fan 1 is not turning: 40 rpm for 10 s in manual at 2797 rpm: its target goes to its maximum, 4744 rpm, until it turns (1 more times in the last 12 min)",
    "09/12 12:48:19 fan 0 turns again: 4343 rpm after 15 s",
    "09/12 13:01:20 fan 1 was not turning for 15 s when fancurve let go of it: now on automatic",
    "09/12 13:05:42 fan 0 was not turning for 10 s, then 42 s went by without a reading: counted again from now",
]

/// What a log could also hold: typed by hand, from another program, from an older fancurve, or a message of
/// fancurve's with something else where a field goes.
private let otherLines = [
    "note to self: the wifi password is hunter2",
    "06/12 09:00:01 note to self: the wifi password is hunter2",
    "06/12 09:00:26 average 91.5 °C, reading 92.0 °C (TCMb) -> maximum (heavy load), rpm 5336/5782 (written) and Alice was here",
    "06/12 09:00:02 profile moderate (charger) for alice@example.com",
    "06/12 09:00:02 profile banana (charger)",
    "06/12 09:00:01 history ../../Users/alice/notes.ring: open failed (No such file or directory), retrying every minute",
    "06/12 09:00:01 history temps-5s.ring: open failed (see /Users/alice/todo.txt), retrying every minute",
    "06/12 09:00:01 socket /Users/alice/x.sock cannot be opened (Permission denied): the Fan Monitor app will not be able to send commands",
    "06/12 09:00:01 cannot write /Users/alice/settings: after a restart the previous settings come back",
    "06/12 09:12:02 power mode: whatever Alice typed here",
    "08/12 10:09:40 quiet: reading 100.2 °C (Alice, 100 °C or more): Low Power until quiet ends",
    "08/12 10:01:12 quiet: power mode (ac) from High Power to hunter2 until quiet ends",
    "06/12 09:00:01 SMC: Alice’s MacBook Pro",
    "06/12 09:00:01 fancurve 0.1.0 (build 1) on Alices-MacBook-Pro.local",
    "06/12 09:00:01 fancurve C02ZK1ABMD6T (build 1)",
    "06/12 09:00:01 history temps-5s.ring: open failed (Permission denied) by alice, retrying every minute",
    "06/12 09:00:01 history alice.ring: back to normal",
    "06/12 09:00:01 history temps-5s.ring: hunter failed (Permission denied), retrying every minute",
    "06/12 09:00:01 fancurve hunter2 (build 1)",
    "05/12 23:04:49 media 35.5 °C, lettura 35.6 °C (TCMb) -> automatico, giri 0/0",
    "Dec  6 09:00:01 Alices-MacBook-Pro fancurve[123]: started",
    "06/12 09:00:01 fancurve 0.1.0 (build 1)\u{1B}[31m",
    "  06/12 10:24:00 stopped: fans on automatic",
    "06/12 09:00:00 fancurve.err was 1048577 bytes and could not become fancurve.err.old (see /Users/alice): emptied",
    "06/12 09:00:00 /Users/alice/notes.log was 52428801 bytes: it is now /Users/alice/notes.log.old and a new one starts",
    "06/12 10:15:00 full wake: System Capabilities Alice’s MacBook Pro at the notification",
    "06/12 09:00:02 power mode (ac) at start: macOS has powermode 1: hunter2",
    "06/12 09:17:00 power mode (ac): stopped writing powermode 2 after 4 attempts (4 timed out) in 181 s: ask alice",
    "09/12 09:00:02 power mode (usb): this Mac has no High Power: lowpowermode, Automatic or Low Power",
    "09/12 09:00:02 power mode (ac): this Mac has no High Power: lowpowermode, Automatic or Low Power at alice's desk",
    "06/12 09:08:00 macOS does not give up the fans: they stay with Apple, retrying in 10 minutes (alice was here)",
    "09/12 12:48:14 fan 0 is not turning: 0 rpm for 10 s in manual at 4296 rpm: its target goes to its maximum, 4296 rpm, until it turns (ask alice)",
    "09/12 13:01:20 fan 1 was not turning for 15 s when fancurve let go of it: now in Alice's lap",
    "09/12 13:05:42 fan 0 was not turning for 10 s, then 42 s went by at Alice's: counted again from now",
    "",
    "   ",
]

/// The format strings of fancurve.c's logf_ calls: every string of the first argument, adjacent ones joined.
private func daemonFormats(in source: String) -> [String] {
    var formats: [String] = []
    var rest = source[...]
    while let call = rest.range(of: "logf_(") {
        rest = rest[call.upperBound...]
        var depth = 0, inString = false, escaped = false, current = "", pending: String?
        scan: for character in rest {
            if inString {
                if escaped {
                    current.append(character == "n" ? "\n" : character)
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                    pending = (pending ?? "") + current
                } else {
                    current.append(character)
                }
                continue
            }
            switch character {
            case "\"": (inString, current) = (true, "")
            case _ where character.isWhitespace: continue
            case "(": depth += 1
            case ")" where depth == 0, "," where depth == 0: break scan
            case ")": depth -= 1
            default: break
            }
            if !inString, let done = pending {
                formats.append(done)
                pending = nil
            }
        }
        if let pending { formats.append(pending) }
    }
    return formats
}

struct DaemonLogTests {
    @Test func `every message fancurve writes is known`() {
        for line in daemonLines { #expect(DaemonLog.isKnown(line), "\(line)") }
    }

    @Test func `power history shares the allowlisted ring messages`() {
        let lines = ["06/12 09:01:01 history power-1m.ring: open failed (Permission denied), retrying every minute",
                     "06/12 09:01:01 history power-1m.ring: back to normal",
                     "06/12 09:01:01 history power-1m.ring: wall clock moved backwards, restarting minute sampling"]
        #expect(DaemonLog.reportable(lines) == lines)
        #expect(!DaemonLog.isKnown("06/12 09:01:01 history power-1m.ring: AdapterDetails"))
    }

    @Test func `a line in any other shape is not known`() {
        for line in otherLines { #expect(!DaemonLog.isKnown(line), "\(line)") }
        #expect(!DaemonLog.isKnown("06/12 09:00:02 profile moderate (charger)" + String(repeating: " ", count: 500)))
    }

    @Test func `other lines are left out and counted where they were`() {
        let mixed = [daemonLines[0], otherLines[0], otherLines[1], otherLines[2], daemonLines[1], otherLines[3]]
        #expect(DaemonLog.reportable(mixed) == [daemonLines[0], "(3 other lines omitted)", daemonLines[1], "(1 other line omitted)"])
        #expect(DaemonLog.reportable(daemonLines) == daemonLines)
        #expect(DaemonLog.reportable(otherLines) == ["(\(otherLines.count) other lines omitted)"])
        #expect(DaemonLog.reportable([]).isEmpty)
    }

    @Test func `the report carries fancurve's lines and only a count of the others and scrubs the fields`() {
        var inputs = DiagnosticInputs()
        // A version shaped like an address is a version to the list, and the scrubber still takes it out.
        inputs.log = [daemonLines[16], otherLines[1], otherLines[11], "06/12 09:00:01 fancurve 10.0.0.1 (build 1)"]
        let text = DiagnosticReport.text(inputs, description: "")
        #expect(text.contains("```text\n06/12 09:00:01 start: 2 fans, 138 chip sensors\n(2 other lines omitted)\n06/12 09:00:01 fancurve <ip> (build 1)\n```"))
        #expect(!text.contains("hunter2") && !text.localizedCaseInsensitiveContains("alice"))
    }

    @Test func `a limit as large as a float keeps its line in the report`() {
        // (10 Dec 2026) %.0f took 7 digits at most, so 1e30 as a fan's maximum left the line out of Report a Problem
        let line = "06/12 10:03:01 fan 1: limits 1499 to 1000000015047466219876688855040 rpm look wrong: fancurve does not drive it until they are right"
        #expect(DaemonLog.isKnown(line) && DaemonLog.reportable([line]) == [line])
        #expect(!DaemonLog.isKnown(line.replacingOccurrences(of: "1000000015047466219876688855040", with: String(repeating: "9", count: 40))))
        var inputs = DiagnosticInputs()
        inputs.log = [line]
        // the scrubber takes any run of 16 hex digits or more, so the number goes, the line stays
        #expect(DiagnosticReport.text(inputs, description: "").contains("fan 1: limits 1499 to <hex> rpm look wrong: fancurve does not drive it"))
    }

    @Test func `every format in fancurve's source has its place in the list`() throws {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../../fancurve.c").standardizedFileURL
        let source = try String(contentsOf: file, encoding: .utf8)
        let formats = daemonFormats(in: source)
        #expect(formats.count >= 50)
        let known = Set(DaemonLog.formats.map(\.format)).union(DaemonLog.localOnlyFormats)
        for format in formats {
            #expect(known.contains(format), "fancurve.c logs \"\(format)\": classify it in DaemonLog and restrict any fields that enter the report")
        }
        // The two fields of the history line that fancurve.c spells out: the ring files and the steps that can fail on one.
        let rings = source.matches(of: /"([a-z0-9-]+\.ring)"/).map { String($0.1) }
        let steps = source.matches(of: /ring_fail\(\w+, "(\w+)"\)/).map { String($0.1) }
        #expect(rings.count >= 6 && steps.count >= 5)
        for ring in rings { #expect(DaemonLog.isKnown("06/12 09:00:01 history \(ring): back to normal"), "\(ring)") }
        for step in steps {
            #expect(DaemonLog.isKnown("06/12 09:00:01 history events.ring: \(step) failed (Permission denied), retrying every minute"), "\(step)")
        }
    }

    @Test func `the sleep listener logs only fixed reasons and durations`() {
        let stamp = "19/12 13:15:12 "
        for reason in ["lookup", "creation", "registration", "acknowledgement", "DarkWake delivery"] {
            #expect(DaemonLog.isKnown(stamp + "IOPMConnection \(reason) failed: relying on legacy sleep notifications and clocks"))
        }
        let gap = stamp + "an unannounced sleep of 110 s: restarting fan control"
        #expect(DaemonLog.isKnown(gap) && DaemonLog.isKnown(gap + " (handback failed)"))
        #expect(DaemonLog.isKnown(stamp + "PreventSystemSleep on AC: resuming in DarkWake after 10 s (System Capabilities 9)"))
        let returns = [stamp + "CPU back after 0 s: resuming (video off)", stamp + "CPU back after 3 s: resuming (video on)"]
        #expect(DaemonLog.reportable(returns) == returns)
        #expect(!DaemonLog.isKnown(stamp + "CPU back after 3 s: resuming (video alice)"))
        #expect(!DaemonLog.isKnown(gap + " (alice)"))
        #expect(!DaemonLog.isKnown(stamp + "IOPMConnection alice failed: relying on legacy sleep notifications and clocks"))
    }

    @Test func `the lid and battery and session lines are known and never carry a name or an id`() {
        for line in ["lid: closed", "lid: not known (AppleClamshellState and MSLD disagree)", "AppleClamshellCausesSleep: no",
                     "sleep disabled (pmset disablesleep): not readable", "console user: present", "battery temperature: TB1T",
                     "battery temperature: NOT readable (no plausible value)", "boot session id: readable",
                     "external display with the lid closed: yes (provisional reading)",
                     "lid awake: L2 (l1_too_long)", "lid awake: L1 (fans_at_max)", "lid awake: L1: temperatures back to normal",
                     "lid awake: L1 (spike)", "lid awake: L1: Low Power in effect", "lid awake: L1: Low Power was already on",
                     "lid awake: L1: Low Power not in effect", "lid awake: L1 over: cool, with an external display",
                     "lid awake: assertion refused (-536870212)"] {
            #expect(DaemonLog.isKnown("13/12 09:00:01 " + line), "\(line)")
        }
        #expect(!DaemonLog.isKnown("13/12 09:00:01 console user: alice"))
        #expect(!DaemonLog.isKnown("13/12 09:00:01 boot session id: 00000000-1111-2222-3333-444444444444"))
        #expect(!DaemonLog.isKnown("13/12 09:00:01 battery temperature: Tp01"))
    }

    /// (7 Dec) fancurve's new lines go in the report next to the old ones that older services still write; the lines that
    /// name the process behind the heat never do.
    @Test func `old and new daemon lines are known and the process behind the heat stays out`() {
        let known = [
            "06/12 09:00:01 chip hot: keeping the Mac awake",
            "06/12 09:00:01 chip hot: keeping the Mac awake (average 71.2 °C, 68 °C or more for 30 s)",
            "06/12 09:00:01 no longer keeping the Mac awake",
            "06/12 09:00:01 no longer keeping the Mac awake (average under 64 °C for 180 s)",
            "06/12 09:00:01 profile moderate (battery)",
            "06/12 09:00:01 power source: charger -> battery, profile apple (was moderate)",
            "06/12 09:00:01 power source: battery -> charger, profile moderate as before",
            "06/12 09:00:01 a reading of 81.3 °C (Tp01) took the average to 68.4 °C, the next one back to 66.9 °C (first threshold 68 °C): fans not started (3 more times in the last 10 min)",
            "06/12 09:00:01 stopping: signal 15",
            "06/12 09:00:01 quiet for a call: fans to Apple and automatic power mode, until the app renews it",
            "06/12 09:00:01 quiet for a call: fans to Apple and automatic power mode, for 150 s unless the app renews it",
            "06/12 09:00:01 battery charge not readable: not keeping the Mac awake on battery",
        ]
        for line in known { #expect(DaemonLog.isKnown(line), "\(line)") }
        let private_ = [
            "06/12 09:00:01 behind the heat: java (Gradle daemon), pid 812, 612 % CPU: the fans hold while it is at work",
            "06/12 09:00:01 behind the heat: java has exited: the fans no longer wait for it",
            "06/12 09:00:01 behind the heat: java, pid 812, is done (3 % CPU): the fans no longer wait for it",
            "06/12 09:00:01 behind the heat: nobody to name any more: java was a short burst",
            "06/12 09:00:01 behind the heat: nobody to name any more: java is done and nothing else is busy enough",
        ]
        for line in private_ { #expect(!DaemonLog.isKnown(line), "\(line)") }
        #expect(DaemonLog.reportable(private_) == ["(5 other lines omitted)"])
    }
}
