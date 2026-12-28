#!/bin/sh
# Simulator for fancurve: the real daemon (fancurve.c) with a fake SMC, clocks, power source, assertions and pmset, time
# 20 times faster, files in a temporary folder. Tests socket, commands, profiles, manual, Power Nap, ring files and a
# second start; then the SMCs of the other Macs (M4 laptop with Ftst, M1 with one fan, MacBook Air without
# fans, missing mode key, manual refused, Ftst that does not return to 0, sensors that turn off), quiet
# during calls with a daemon that dies halfway, the way down with and without a responsible process, on a cool chip and after a profile change ("descent"), the
# first step out of Apple's control waiting for a second reading, with the lines for a power source that changes and
# a process named and dropped ("first-step"), the Mac kept awake only after 30 s of heat ("awake-wait"), the
# one-hour history carried over with a read and an allocation that fail ("ring") and with the daemon killed in the
# middle ("ringkill", "ringkill2"), the power mode chosen by the user or changed by hand ("energy", then "energy2"
# after the daemon died), the choice migrated from retired profiles across a stop and a restart, from the settings an older
# daemon left ("choice", "choice2"), a Mac without High Power, whose pmset has only lowpowermode: a choice, a call during
# Low Power and the call's own Low Power, a change in System Settings, a stop that puts the mode back and the restart
# ("lowpower", "lowpower2"), and a Mac with High Power whose pmset shows only lowpowermode for a while ("lowpower-flip"), a mode
# changed by hand and announced by macOS ("mode-…", and "lid-mode-…" with the lid closed), the Macs
# known only by research (M6 laptop and Mac mini, MacBook Neo with and without a fan), a Mac with ten fans, SIGTERM
# with confirmed energy choices, a call and a refusing pmset ("term" to "term3"), a pmset write that hangs once
# ("pm-timeout"), the faults of Ftst and of single fans ("ftst",
# "stuck2", "restart", "m5x"), the power mode across a restart ("release", "release2"), the slowest stop ("stop10",
# compared with ExitTimeOut in the two plists), DarkWake and sleep with and without powerd notifications
# ("sleep-dark", "sleep-dark-m4", "sleep-fallback", "sleep-silent"), including CPU-on returns after a short sleep or
# an aborted sleep, a start inside a DarkWake ("wake-start", "wake-unsure"), a restart after
# the user changed the power mode during a call ("energy-crash", and "energy-crash-call" with the call renewed before the first read), a day of use and a day of faults against the log's
# budget ("day", "day-faults"), the caps of fancurve.err and fancurve.log ("errcap", "logcap"), a fan taken back while it
# coasts after a stop that reads 0 rpm, on the 16" M1 Pro of 9 Dec 2026 and on the M4 laptop with Ftst ("stall",
# "stall-m4"), the levels on each fan's own limits on that M1 Pro, and limits that are not plausible or cannot be read
# ("levels", "levels-bad"), the M4 laptop with a fan whose limits are not plausible ("m4-limits") and the M1 whose one fan
# has none ("m1-limits"), the lid, the battery, the session, the verified sleep and L3's record ("lid"), a Mac that cools
# at L1 ("lid-l1-cooled"), one that stays armed through peaks of heat ("lid-arm-peak"), Low Power tried for a minute before
# sleep ("lid-spike", "lid-trip", "lid-replay", "lid-burst"), L1 that ends with an external display ("lid-dock"), another app that prevents
# sleep, with the ladder and with the guard ("lid-other-", "lid-guard-other-"), the dev build's commands and ladder ("dev"), the fans CLI on the fake SMC ("cli", "cli5"), and uninstall.sh:
# its power-mode restore and the whole script on a fake disk. It does not touch the system and needs no sudo, but it
# must be able to open a Unix socket.
#   sim/run.sh            (the work folder $W is removed when the run passes; a failing run keeps it and prints it)
#   SIM_KEEP=1 sim/run.sh (keeps it and prints it also when the run passes)
F=$(cd "$(dirname "$0")/.." && pwd)
W=$(mktemp -d "${TMPDIR:-/tmp}/fancurve-sim.XXXXXX") || exit 1
trap 'if [ "$?" = 0 ] && [ "${SIM_KEEP:-}" != 1 ]; then rm -rf "$W"; else echo "folder: $W"; fi' EXIT
mkdir -p "$W/run" "$W/db" "$W/set" || exit 1
. "$F/sim/pmset-fixture.sh"
pmset_fake "$W/pmset-fake" "$W"
pmset_fake "$W/pmset-fake-o" "$W/o"
cc -O1 -Wall -Wextra -Wno-unused-value -I"$F" -DRUN_DIR="\"$W/run\"" -DDB_DIR="\"$W/db\"" -DSETTINGS_DIR="\"$W/set\"" \
   -DPMSET="\"$W/pmset-fake\"" -framework IOKit -o "$W/sim" "$F/sim/sim.c" || exit 1
"$W/sim" || { echo "--- log"; tail -60 "$W/run/fancurve.log"; exit 1; }
"$W/sim" "$(cat "$W/run/last_seq")" || { tail -20 "$W/run/fancurve.log"; exit 1; }
# The other Macs: the same simulator with its own folders, emptied on every round; each one's log stays in $W/<mac>.log.
cc -O1 -w -I"$F" -DRUN_DIR="\"$W/o/run\"" -DDB_DIR="\"$W/o/db\"" -DSETTINGS_DIR="\"$W/o/set\"" \
   -DPMSET="\"$W/pmset-fake-o\"" -framework IOKit -o "$W/sim-other" "$F/sim/sim.c" || exit 1
# quiet2, ringkill2, energy2, release2, choice2, lowpower2, term2 and term3 are the restart after the one before: they start from the folders that left.
for M in m4 stuck lowtg ftst stuck2 restart m1 air nomode refuse m5x sensors pm-stall pm-timeout pm-stop quiet quiet2 descent first-step awake-wait ring ringkill ringkill2 energy energy2 release release2 choice choice2 lowpower lowpower2 lowpower-flip mode-signal mode-refused mode-broken mode-burst mode-own mode-retry mode-call mode-pending mode-sleep migrate-0 migrate-1 migrate-2 migrate-3 m6 m6mini neo neofan fans10 stop10 term term2 term3 term-owned term-owned-restart no-power-notifications sleep-dark sleep-dark-m4 sleep-fallback sleep-silent wake-start wake-unsure energy-crash energy-crash-call day day-faults errcap errcap-link errcap-dir errcap-small errcap-fallback logcap logcap-fail stall stall-m4 levels levels-bad m4-limits m1-limits peer lid lid-arm lid-regime lid-heat lid-spike lid-trip lid-spike-cooled lid-spike-one lid-spike-one-refused lid-replay lid-spike-refused lid-spike-timeout lid-spike-no-read lid-spike-late lid-spike-blind lid-spike-blind-hot lid-spike-noline lid-spike-noline-hot lid-spike-lost lid-spike-low-on lid-spike-maxc lid-spike-reread lid-spike-reread-hot lid-spike-reread-noline lid-spike-reread-noline-hot lid-spike-reread-one lid-spike-reread-one-hot lid-spike-unknown lid-spike-unknown-l1 lid-mode-on lid-mode-off lid-mode-off-user lid-mode-off-cool lid-mode-fight lid-dock lid-dock-load-103-72 lid-dock-load-94-76 lid-dock-load-106-76 lid-dock-rounds lid-dock-woke lid-dock-refused lid-dock-inflight lid-dock-inflight-done lid-dock-unplug lid-dock-lease lid-dock-open lid-dock-call lid-dock-crash lid-dock-restart lid-burst lid-burst-low-on lid-batt lid-l3-restart lid-l3-malformed lid-shutdown-retry lid-low-power-timeout lid-airflow lid-unplug lid-lease lid-console lid-refused lid-reading lid-lease-sleep lid-heat-sleep lid-l1-sleep lid-l1-cooled lid-bounce lid-shutdown-open lid-woke lid-other-heat lid-other-lease lid-other-heat-l3 lid-other-heat-l3-refused lid-other-lease-l3 lid-other-lease-l3-refused lid-arm-closed lid-arm-peak lid-darkwake lid-darkwake-fans lid-term lid-powerd lid-crash lid-reboot cli cli5 power-ring-history power-ring-clock-day power-ring-clock-hour power-ring-clock-jitter power-ring-clock-restart power-ring-desktop power-ring-wrap power-ring-short power-ring-large power-ring-version power-ring-magic power-ring-record power-ring-counters power-ring-symlink power-ring-hardlink; do
  case $M in lid-l3-restart|lid-reboot|lid-dock-restart|quiet2|ringkill2|energy2|release2|choice2|lowpower2|term2|term3|term-owned-restart) ;; *) rm -rf "$W/o" && mkdir -p "$W/o/run" "$W/o/db" "$W/o/set" || exit 1;; esac
  "$W/sim-other" $M; RC=$?
  cp "$W/o/run/fancurve.log" "$W/$M.log" 2>/dev/null
  [ $M != stop10 ] || cp "$W/o/run/stop_seconds" "$W/stop10.seconds" 2>/dev/null
  [ $RC = 0 ] || { echo "--- log"; tail -60 "$W/$M.log"; exit 1; }
done
# Exercise the external closed-lid guard on the release daemon. Keep the disk only across the two abrupt exits.
for G in flow displays ladder wake rising keep reboot stop crash restart air desktop \
  other-average other-answer other-battery other-l3 other-l3-refused other-fallback other-l3-fallback \
  review-desk-report review-desk-late review-ask-sleep review-close review-cool review-cool-low review-cool-user \
  review-manual-floor review-manual-floor-apple review-dock review-off-hot review-odd review-odd-ladder \
  review-odd-closed-sleep review-odd-dock review-switch-keep review-switch-sleep \
  review-fresh-sleep-open review-fresh-sleep-dock review-fresh-sleep-dock-report review-fresh-sleep-dock-lease review-fresh-sleep-uid \
  review-fresh-l3-open review-fresh-l3-dock review-fresh-l3-dock-report review-fresh-l3-retry-open review-fresh-l3-retry-dock \
  review-fresh-l3-retry-dock-report review-owner-latch review-owner-level review-owner-sleep; do
  case $G in reboot|restart) ;; *) rm -rf "$W/o" && mkdir -p "$W/o/run" "$W/o/db" "$W/o/set" || exit 1;; esac
  "$W/sim-other" "lid-guard-$G" || { echo "--- log"; tail -60 "$W/o/run/fancurve.log"; exit 1; }
done
# The dev build (-DDEV_PROBES, scripts/dev-daemon.sh): the ladder and guard, in folders of their own.
pmset_fake "$W/pmset-fake-d" "$W/d"
cc -O1 -w -I"$F" -DDEV_PROBES -DRUN_DIR="\"$W/d/run\"" -DDB_DIR="\"$W/d/db\"" -DSETTINGS_DIR="\"$W/d/set\"" \
   -DPMSET="\"$W/pmset-fake-d\"" -framework IOKit -o "$W/sim-dev" "$F/sim/sim.c" || exit 1
mkdir -p "$W/d/run" "$W/d/db" "$W/d/set" || exit 1
"$W/sim-dev" dev || { echo "--- log"; tail -60 "$W/d/run/fancurve.log"; exit 1; }
# Who is Fan Monitor: the real check of a client's code signature (peer_signed), which the scenarios above replace
# with a fake. One client, copies of it signed ad-hoc in different ways, and for each what install.sh --trust-app
# would write (dr, the same line of install.sh): only the build that was named, on the hardened runtime and with no
# entitlement that lets another process into it, is accepted.
dr() { eval "$(sed -n '/^designated_requirement() {/,/^}$/p' "$F/install.sh")"; designated_requirement "$1"; }
cc -O1 -DPEER_CLIENT -o "$W/peer-plain" "$F/sim/peer.c" || exit 1
cc -O1 -w -I"$F" -DRUN_DIR="\"$W/run\"" -DDB_DIR="\"$W/db\"" -DSETTINGS_DIR="\"$W/set\"" -DPMSET="\"$W/pmset-fake\"" \
   -framework IOKit -o "$W/peer-test" "$F/sim/peer.c" || exit 1
for V in named trusted soft debug; do cp "$W/peer-plain" "$W/peer-$V" || exit 1; done
printf '<?xml version="1.0" encoding="UTF-8"?><plist version="1.0"><dict><key>com.apple.security.get-task-allow</key><true/></dict></plist>' > "$W/peer-debug.plist"
codesign -f -s - -i dev.neednerd.fanmonitor --options runtime "$W/peer-named" 2>/dev/null &&  # claims to be the app, with no certificate
  codesign -f -s - --options runtime "$W/peer-trusted" 2>/dev/null &&
  codesign -f -s - "$W/peer-soft" 2>/dev/null &&                                               # no hardened runtime
  codesign -f -s - --options runtime --entitlements "$W/peer-debug.plist" "$W/peer-debug" 2>/dev/null || { echo "codesign failed"; exit 1; }
"$W/peer-test" "$W/run/peer.sock" \
  "$W/peer-plain" - 0  "$W/peer-named" - 0  "$W/peer-trusted" - 0 \
  "$W/peer-trusted" "$(dr "$W/peer-trusted")" 1  "$W/peer-plain" "$(dr "$W/peer-trusted")" 0 \
  "$W/peer-named" "$(dr "$W/peer-named")" 1  "$W/peer-soft" "$(dr "$W/peer-soft")" 0  "$W/peer-debug" "$(dr "$W/peer-debug")" 0 \
  || exit 1
bash "$F/sim/security.sh" || exit 1
# stop10 measured how long fancurve takes to stop with ten fans whose SMC confirms every write and changes nothing.
# launchd must wait longer in both plists (ExitTimeOut), or it kills fancurve before the fans are back with macOS:
# 15 s more than measured, for an Ftst that does not clear (10 s of retries) and a slow pmset (5 s).
SN=0; SF=0
expect() {  # expect WHAT GOT WANTED
  SN=$((SN + 1)); [ "$2" = "$3" ] || { SF=$((SF + 1)); echo "FAIL $1: got '$2', expected '$3'"; }
}
STOP=$(cat "$W/stop10.seconds" 2>/dev/null)
for P in "$F/dev.neednerd.fancurve.plist" "$F/app/LaunchDaemons/dev.neednerd.fancurve.plist"; do
  T=$(sed -n 's/.*<key>ExitTimeOut<\/key><integer>\([0-9]*\)<\/integer>.*/\1/p' "$P")
  expect "ExitTimeOut ${T:-missing} in ${P#$F/} against a stop of ${STOP:-?} s + 15" \
         "$([ -n "$T" ] && [ -n "$STOP" ] && [ "$T" -ge $((STOP + 15)) ] && echo covers)" covers
done
# install.sh: the function that recognises a registration of the app in macOS's list of background items.
reg() {
  ( LABEL=dev.neednerd.fancurve; eval "$(sed -n '/^registered_by_app() {/,/^}$/p' "$F/install.sh")"
    registered_by_app "$1" ) 2>/dev/null; echo $?
}
expect "install.sh sees the app's registration" "$(reg "$(printf '  Identifier: 16.dev.neednerd.fancurve\n  URL: Contents/Library/LaunchDaemons/dev.neednerd.fancurve.plist\n')")" 0
expect "install.sh: its own plist is not the app's" "$(reg "  URL: file:///Library/LaunchDaemons/dev.neednerd.fancurve.plist")" 1
expect "install.sh: nothing registered" "$(reg "")" 1
# uninstall.sh: the function that puts the power modes back, run here on settings files written for the purpose with
# a pmset that keeps the two modes, takes note of the writes, refuses the modes listed and accepts without effect the
# ones listed after (exit 0, mode unchanged). (The fake used to only take note: since uninstall.sh reads the mode
# back after every write, 5 Dec E4, it has to answer "pmset -g custom" with what was really set.)
UN=0; UF=0
# Both sources start in Low Power unless the initial modes are supplied. With "low", the fixture reports
# only lowpowermode, notes that key in each write and refuses a different key or mode 2.
un() {  # un SETTINGS REFUSED-MODES EXPECTED-PMSET-WRITES EXPECTED-RESULT [MODES-WITHOUT-EFFECT] [low] [INITIAL-AC] [INITIAL-BATTERY]
  rm -f "$W/un-log" "$W/un-settings"; [ "$1" = none ] || printf '%b' "$1" > "$W/un-settings"
  ( REFUSE=" $2 "; IGNORE=" $5 "; AC=${7:-1}; BATT=${8:-1}; KEY=powermode
    [ "$6" = low ] && KEY=lowpowermode
    pmset() {
      if [ "$1" = -g ]; then printf 'Battery Power:\n %-20s %s\nAC Power:\n %-20s %s\n' $KEY "$BATT" $KEY "$AC"; return 0; fi
      if [ "$2" = powermode ]; then echo "$1 $3" >> "$W/un-log"; else echo "$1 $2 $3" >> "$W/un-log"; fi
      [ "$2" = $KEY ] || return 1
      [ $KEY = powermode ] || [ "$3" != 2 ] || return 1
      case "$REFUSE" in *" $3 "*) return 1;; esac
      case "$IGNORE" in *" $3 "*) return 0;; esac
      case "$1" in -c) AC=$3;; -b) BATT=$3;; esac
    }
    eval "$(sed -n '/^pm_read() {$/,/^}$/p; /^pm_now() {/p; /^pm_set() {$/,/^}$/p; /^restore_power_modes() {$/,/^}$/p' "$F/uninstall.sh")"
    restore_power_modes "$W/un-settings" >/dev/null ); RC=$?
  OUT="$(cat "$W/un-log" 2>/dev/null | tr '\n' ',') rc=$RC"
  UN=$((UN + 1)); [ "$OUT" = "$3 rc=$4" ] || { UF=$((UF + 1)); echo "FAIL uninstall: '$1' refusing '$2' ignoring '$5' gave '$OUT', expected '$3 rc=$4'"; }
}
NONE='saved_powermode_ac=-1\nsaved_powermode_battery=-1\nuser_powermode_ac=-1\nuser_powermode_battery=-1\n'
un "lid_saved_powermode_ac=2\nuser_powermode_ac=-1\n" "" "-c 2," 0  # leftover closed-lid Low Power
un "$NONE" "" "" 0                                                             # nothing changed: pmset is not called
un none "" "" 0                                                                # no settings file
un 'profile_ac=low-power\nsaved_powermode_ac=2\nsaved_powermode_battery=-1\n' "" "" 0   # settings of a version before the choice
un 'saved_powermode_ac=2\nsaved_powermode_battery=0\nuser_powermode_ac=1\nuser_powermode_battery=-1\n' "" "-c 1,-b 0," 0  # the choice first
un 'saved_powermode_ac=0\nsaved_powermode_battery=-1\nuser_powermode_ac=2\nuser_powermode_battery=-1\n' "2" "-c 2,-c 0," 0  # refused: the one found
un 'saved_powermode_ac=-1\nsaved_powermode_battery=-1\nuser_powermode_ac=-1\nuser_powermode_battery=2\npending_powermode_battery=1\n' "2" "-b 2," 0      # refused, nothing found: dropped
un 'saved_powermode_ac=2\nsaved_powermode_battery=1\nuser_powermode_ac=-1\nuser_powermode_battery=-1\n' "2" "-c 2," 1       # cannot put back: stop there
un 'saved_powermode_ac=7\nsaved_powermode_battery=x\nuser_powermode_ac=12\nuser_powermode_battery=\n' "" "" 0               # not a mode: ignored
# A confirmed legacy choice requires no uninstall write.
un 'profile_ac=low-power\nsaved_powermode_ac=-1\nsaved_powermode_battery=-1\nuser_powermode_ac=2\nuser_powermode_battery=-1\nreleased_powermode_ac=0\n' "" "" 0
# (5 Dec, E4) pmset exits with 0 and the mode stays as it was: not put back
un 'saved_powermode_ac=2\nsaved_powermode_battery=-1\nuser_powermode_ac=-1\nuser_powermode_battery=-1\n' "" "-c 2," 1 "2"   # the one found has no effect: stop there
un 'saved_powermode_ac=0\nsaved_powermode_battery=-1\nuser_powermode_ac=2\nuser_powermode_battery=-1\n' "" "-c 2,-c 0," 0 "2"  # the choice has no effect: the one found
# (9 Dec 2026) A Mac without High Power: the mode goes back with lowpowermode; a 2 is never written there: Automatic,
# the nearest mode, in its place, as fancurve plans it (a choice of it, or a High Power saved before the line went)
L='saved_powermode_battery=-1\nuser_powermode_battery=-1\n'
un "saved_powermode_ac=0\nuser_powermode_ac=-1\n$L" "" "-c lowpowermode 0," 0 "" low                       # a call's Low Power: Automatic back
un 'saved_powermode_ac=-1\nsaved_powermode_battery=0\nuser_powermode_ac=-1\nuser_powermode_battery=1\npending_powermode_battery=1\n' "" "-b lowpowermode 1," 0 "" low  # the choice first
un "saved_powermode_ac=-1\nuser_powermode_ac=2\npending_powermode_ac=1\n$L" "" "-c lowpowermode 0," 0 "" low  # High Power waiting: Automatic
un "saved_powermode_ac=1\nuser_powermode_ac=2\npending_powermode_ac=1\n$L" "" "-c lowpowermode 0," 0 "" low   # the choice first, as Automatic
un "saved_powermode_ac=2\nuser_powermode_ac=-1\n$L" "" "-c lowpowermode 0," 0 "" low                       # High Power saved: Automatic
un "saved_powermode_ac=0\nuser_powermode_ac=-1\n$L" "0" "-c lowpowermode 0," 1 "" low                    # refused: stop there
N='saved_powermode_ac=-1\nsaved_powermode_battery=-1\nuser_powermode_ac=-1\nuser_powermode_battery=-1\n'
G='lid_saved_powermode_ac=-1\nlid_guard=1\n'
un "$N${G}lid_guard_saved_powermode_ac=2\nlid_guard_saved_powermode_battery=-1\n" "" "-c 2," 0
un "$N${G}lid_guard_saved_powermode_ac=-1\nlid_guard_saved_powermode_battery=0\n" "" "-b 0," 0
un "$N${G}lid_guard_saved_powermode_ac=2\nlid_guard_saved_powermode_battery=0\n" "" "-c 2,-b 0," 0
un "$N${G}lid_guard_saved_powermode_ac=-1\nlid_guard_saved_powermode_battery=-1\n" "" "" 0
un "$N${G}lid_guard_saved_powermode_ac=7\nlid_guard_saved_powermode_battery=x\n" "" "" 0
un "saved_powermode_ac=2\nuser_powermode_ac=-1\nlid_guard_saved_powermode_ac=0\n" "" "-c 2," 0             # the call's saved mode wins
un "saved_powermode_battery=2\nuser_powermode_battery=-1\nlid_guard_saved_powermode_battery=0\n" "" "-b 2," 0
un "lid_saved_powermode_ac=2\nlid_guard_saved_powermode_ac=0\n" "" "-c 2," 0                                # the ladder's wins on power
un "lid_saved_powermode_ac=2\nlid_guard_saved_powermode_battery=0\n" "" "-c 2,-b 0," 0
un "user_powermode_battery=2\npending_powermode_battery=1\nlid_guard_saved_powermode_battery=0\n" "" "-b 2," 0  # waiting choice first
un "user_powermode_battery=2\npending_powermode_battery=1\nlid_guard_saved_powermode_battery=0\n" "2" "-b 2,-b 0," 0
un "lid_guard_saved_powermode_ac=0\nlid_guard_saved_powermode_battery=0\n" "0" "-c 0," 1                     # refused: kept
un "lid_guard_saved_powermode_battery=0\n" "" "-b 0," 1 "0"                                                  # no effect: kept
un "lid_guard_saved_powermode_ac=2\nlid_guard_saved_powermode_battery=0\n" "" "-c lowpowermode 0,-b lowpowermode 0," 0 "" low
un "lid_guard_saved_powermode_ac=0\nlid_guard_saved_powermode_battery=0\n" "" "" 0 "" "" 2 2  # user changed both after stop
un "lid_saved_powermode_ac=2\nlid_guard_saved_powermode_battery=2\n" "" "" 0 "" "" 0 0       # already Automatic
un "lid_guard_saved_powermode_ac=2\nlid_guard_saved_powermode_battery=2\n" "" "-c 2," 0 "" "" 1 2
un "lid_guard_saved_powermode_ac=2\nlid_guard_saved_powermode_battery=2\n" "" "" 0 "" low 0 0
un "lid_guard_saved_powermode_ac=0\n" "" "-c 0," 0 "" "" 9 0                               # unreadable initially, verified after the write
un "saved_powermode_ac=2\n" "" "-c 2," 0 "" "" 0 0                                        # a call still restores
un "lid_guard_saved_powermode_ac=2\nuser_powermode_ac=1\npending_powermode_ac=1\n" "" "-c 1," 0 "" "" 0 0
echo "uninstall: $UN checks, $UF failed"
# uninstall.sh reads pmset as fancurve's parse_powermode does (review, 9 Dec): any powermode line keeps the source on
# powermode, whatever its value; the last line with a value read wins; a value is read as %d reads it.
pmr() {  # pmr PMSET-OUTPUT FLAG EXPECTED
  GOT=$( PMO=$1; pmset() { printf '%b' "$PMO"; }; eval "$(sed -n '/^pm_read() {$/,/^}$/p' "$F/uninstall.sh")"; pm_read "$2" )
  UN=$((UN + 1)); [ "$GOT" = "$3" ] || { UF=$((UF + 1)); echo "FAIL uninstall pm_read: '$1' on $2 gave '$GOT', expected '$3'"; }
}
pmr 'AC Power:\n lowpowermode 1\n powermode 3\n' -c "powermode "                    # an unreadable powermode: no fallback
pmr 'AC Power:\n powermode\n lowpowermode 0\n' -c "powermode "
pmr 'AC Power:\n lowpowermode         1\n' -c "lowpowermode 1"
pmr 'AC Power:\n lowpowermode 0\n lowpowermode 1\n lowpowermode 2\n' -c "lowpowermode 1"  # the last one read wins
pmr 'AC Power:\n powermode 1\n powermode +2\n powermode 9\nBattery Power:\n lowpowermode 1x\n' -c "powermode 2"
pmr 'AC Power:\n powermode 1\nBattery Power:\n lowpowermode 1x\n lowpowermode -0\n' -b "lowpowermode 0"
pmr 'Battery Power:\n lowpowermode 1\nAC Power:\n sleep 1\n' -c "powermode "            # neither: the key it always used
echo "uninstall reads: $UN checks, $UF failed"
# The whole of uninstall.sh, on a copy that takes $W/un for the disk (its ROOT line), with a fake id, launchctl, sleep,
# pmset, stat and ls in front of the real ones (its PATH line) and a fake 'fans'. Each case says what is installed, runs it and compares the
# exit code, the calls made (launchctl bootout, fans, pmset writes) and what is left on the disk.
UNSH=$W/uninstall-copy.sh
# Its root as the real path: the check before it runs 'fans' as root refuses a symbolic link on the way (/var, /tmp)
UNROOT=$(cd "$W" && pwd -P)/un
sed -e "s|^ROOT=.*|ROOT=$UNROOT|" -e "s|^PATH=/usr/bin:|PATH=$W/un-bin:/usr/bin:|" "$F/uninstall.sh" > "$UNSH"
mkdir -p "$W/un-bin"
# The owner and mode install.sh's check reads: root's and 755, or what un-stat gives for that path ("OWNER MODE PATH");
# and the file's real link count when asked (%l)
cat > "$W/un-bin/stat" <<EOS
#!/bin/sh
case "\$2" in *%l*) l=" \$(/usr/bin/stat -f %l "\$3")";; *) l=;; esac
while read -r u m p; do [ "\$p" = "\$3" ] && { echo "\$u \$m\$l"; exit 0; }; done < "$W/un-stat"
echo "0 755\$l"
EOS
# ls as it is, and an access control list that lets everyone write on the path in un-acl
cat > "$W/un-bin/ls" <<EOS
#!/bin/sh
/bin/ls "\$@" || exit
for a; do :; done
[ "\$a" != "\$(/bin/cat "$W/un-acl")" ] || echo " 0: group:everyone allow write"
EOS
printf '#!/bin/sh\necho 0\n' > "$W/un-bin/id"
printf '#!/bin/sh\nexit 0\n' > "$W/un-bin/sleep"
cat > "$W/un-bin/launchctl" <<EOS
#!/bin/sh
case "\$1" in
  print) [ -f "$W/un-loaded" ] && /bin/cat "$W/un-loaded" || exit 113;;
  bootout) echo bootout >> "$W/un-calls"; /bin/rm -f "$W/un-loaded";;
esac
EOS
# With un-pm-low, a Mac without High Power (9 Dec 2026): only lowpowermode, and a write with another key is refused.
cat > "$W/un-bin/pmset" <<EOS
#!/bin/sh
KEY=powermode; [ -f "$W/un-pm-low" ] && KEY=lowpowermode
if [ "\$1" = -g ]; then
  [ ! -f "$W/un-pm-no-mode" ] || exit 1
  echo "Battery Power:"; printf ' %-20s %s\n' \$KEY "\$(/bin/cat "$W/un-pm-batt")"
  echo "AC Power:"; printf ' %-20s %s\n' \$KEY "\$(/bin/cat "$W/un-pm-ac")"
  exit 0
fi
if [ "\$2" = powermode ]; then echo "pmset \$1 \$3" >> "$W/un-calls"; else echo "pmset \$1 \$2 \$3" >> "$W/un-calls"; fi
[ "\$2" = \$KEY ] || exit 1
[ \$KEY = powermode ] || [ "\$3" != 2 ] || exit 1  # lowpowermode has no High Power
case " \$(/bin/cat "$W/un-pm-refuse" 2>/dev/null) " in *" \$3 "*) exit 1;; esac
case " \$(/bin/cat "$W/un-pm-ignore" 2>/dev/null) " in *" \$3 "*) exit 0;; esac
case "\$1" in -c) echo "\$3" > "$W/un-pm-ac";; -b) echo "\$3" > "$W/un-pm-batt";; esac
EOS
chmod +x "$W/un-bin/id" "$W/un-bin/sleep" "$W/un-bin/launchctl" "$W/un-bin/pmset" "$W/un-bin/stat" "$W/un-bin/ls"
LEGACY="program = /usr/local/libexec/fancurve"
APP="program = /Applications/Fan Monitor.app/Contents/MacOS/fancurve"
# unflow WHAT INSTALLED LOADED SETTINGS FANS-EXIT PMSET-REFUSES PMSET-IGNORES EXPECTED [low|lid-low|later-choice|unsafe|folder-link|fans-...]
#   low: a Mac without High Power; unsafe: /usr/local/libexec writable by others; folder-link: it a symbolic link;
#   fans-link, fans-owner, fans-mode, fans-acl: 'fans' a symbolic link, not root's, writable by its group, with an access
#   control list; fans-noexec: not executable; fans-dir: a folder; fans-hardlink: with a second name outside the folder
#   INSTALLED: of plist fancurve fans conf (install.sh's files) and data (settings and history), what is on the disk;
#   "=" first: the disk as the run before left it, as the output told the user to change it (a run after a run)
#   EXPECTED: "rc=N calls=a,b, left=what is still on the disk, said=which failures the output names"
unflow() {
  # never the real disk nor the real tools: without its ROOT and PATH lines the copy is not run, and it differs from
  # uninstall.sh in those two lines alone
  grep -q "^ROOT=$UNROOT\$" "$UNSH" && grep -q "^PATH=$W/un-bin:" "$UNSH" && [ "$(diff "$F/uninstall.sh" "$UNSH" | grep -c '^[<>]')" = 4 ] ||
    { SN=$((SN + 1)); SF=$((SF + 1)); echo "FAIL uninstall flow, $1: the copy of uninstall.sh does not work in $W/un"; return; }
  case $2 in "="*) ;; *) rm -rf "$W/un";; esac
  rm -rf "$W/un-calls" "$W/un-loaded" "$W/un-pm-refuse" "$W/un-pm-ignore" "$W/un-pm-low" "$W/un-pm-no-mode"
  : > "$W/un-stat"; : > "$W/un-acl"
  mkdir -p "$W/un/Library/LaunchDaemons" "$W/un/usr/local/libexec" "$W/un/etc/newsyslog.d" "$W/un/var/run" "$W/un/var/log"
  [ "${9:-}" != folder-link ] || { mv "$W/un/usr/local/libexec" "$W/un/usr/local/real"; ln -s real "$W/un/usr/local/libexec"; }
  echo 0 > "$W/un-pm-ac"; echo 0 > "$W/un-pm-batt"
  [ "${9:-}" != low ] || { : > "$W/un-pm-low"; echo 1 > "$W/un-pm-ac"; }  # the charger left in a call's Low Power
  case ${9:-} in lid-low|no-mode) echo 1 > "$W/un-pm-ac"; echo 1 > "$W/un-pm-batt";; esac
  [ "${9:-}" != no-mode ] || : > "$W/un-pm-no-mode"
  [ "${9:-}" != later-choice ] || echo 2 > "$W/un-pm-ac"
  UNFANS=$UNROOT/usr/local/libexec/fans
  case ${9:-} in
    unsafe) echo "0 777 $UNROOT/usr/local/libexec" > "$W/un-stat";;
    fans-owner) echo "501 755 $UNFANS" > "$W/un-stat";;
    fans-mode) echo "0 775 $UNFANS" > "$W/un-stat";;
    fans-acl) echo "$UNFANS" > "$W/un-acl";;
  esac
  for what in $2; do
    case $what in
      plist) : > "$W/un/Library/LaunchDaemons/dev.neednerd.fancurve.plist";;
      fancurve) printf '#!/bin/sh\n' > "$W/un/usr/local/libexec/fancurve"; chmod +x "$W/un/usr/local/libexec/fancurve";;
      fans) printf '#!/bin/sh\necho "fans $*" >> "%s"\nexit %s\n' "$W/un-calls" "$5" > "$W/un/usr/local/libexec/fans"; chmod +x "$W/un/usr/local/libexec/fans";;
      conf) : > "$W/un/etc/newsyslog.d/dev.neednerd.fancurve.conf";;
      data) mkdir -p "$W/un/Library/Application Support/fancurve" "$W/un/var/db/fancurve"
            printf '%b' "$4" > "$W/un/Library/Application Support/fancurve/settings"; : > "$W/un/var/db/fancurve/temps-5s.ring"
            : > "$W/un/var/db/fancurve/power-1m.ring";;
    esac
  done
  case ${9:-} in
    fans-link) mv "$UNFANS" "$UNFANS.real"; ln -s fans.real "$UNFANS";;
    fans-noexec) chmod -x "$UNFANS";;
    fans-dir) rm -f "$UNFANS"; mkdir "$UNFANS";;
    fans-hardlink) ln "$UNFANS" "$W/un/fans-other-name";;
  esac
  [ -z "$3" ] || echo "	$3" > "$W/un-loaded"
  [ -z "$6" ] || echo "$6" > "$W/un-pm-refuse"
  [ -z "$7" ] || echo "$7" > "$W/un-pm-ignore"
  sh "$UNSH" > "$W/un-out" 2>&1; RC=$?  # its PATH line puts the fakes first
  LEFT=
  for pair in plist:Library/LaunchDaemons/dev.neednerd.fancurve.plist fancurve:usr/local/libexec/fancurve fans:usr/local/libexec/fans \
              conf:etc/newsyslog.d/dev.neednerd.fancurve.conf "settings:Library/Application Support/fancurve/settings" history:var/db/fancurve; do
    [ -e "$W/un/${pair#*:}" ] && LEFT="$LEFT${pair%%:*} "
  done
  SAID=
  grep -q "could not put the power mode back" "$W/un-out" && SAID="${SAID}power "
  grep -q "fans do not read as automatic" "$W/un-out" && SAID="${SAID}fans "
  grep -q "cannot check the fans: it is missing" "$W/un-out" && SAID="${SAID}missing "
  grep -q "cannot check the fans: it is not executable" "$W/un-out" && SAID="${SAID}noexec "
  grep -q "cannot check the fans: /" "$W/un-out" && SAID="${SAID}unsafe "
  grep -q "^fix that folder (sudo chown root:wheel, sudo chmod go-w, sudo chmod -N .*);$" "$W/un-out" && SAID="${SAID}folder "
  grep -q "^replace that link with a real folder owned by root;$" "$W/un-out" && SAID="${SAID}link "
  grep -q "^then delete .*/fans without running it (sudo rm -f .*/fans)" "$W/un-out" && SAID="${SAID}purge "
  grep -q "put a new one there (below) and run uninstall.sh again.$" "$W/un-out" &&
    grep -q "^  sudo install -o root -g wheel -m 755 fans .*/fans$" "$W/un-out" && SAID="${SAID}again "
  # (review 11) building the new 'fans' is a step of its own, before it is put there, never an "or restart the Mac"
  UNB=$(grep -n "^  cc -O2 -framework IOKit -o fans fans.c$" "$W/un-out" | head -1 | cut -d: -f1)
  UNI=$(grep -n "^  sudo install -o root -g wheel -m 755 fans .*/fans$" "$W/un-out" | head -1 | cut -d: -f1)
  [ -n "$UNB" ] && [ -n "$UNI" ] && [ "$UNB" -lt "$UNI" ] && SAID="${SAID}build "
  grep -q "It was deleted without being run" "$W/un-out" && SAID="${SAID}deleted "
  grep -q "^nothing else removed, try again" "$W/un-out" && SAID="${SAID}else "
  grep -q "and it could not be deleted" "$W/un-out" && SAID="${SAID}undeletable "
  grep -q "^nothing removed, but" "$W/un-out" && SAID="${SAID}nothing "
  # (review 11) with install.sh's files and a folder others can change, not "removed": fancurve and 'fans' stay there
  grep -q "^service stopped, settings and history removed, but" "$W/un-out" && SAID="${SAID}stopped "
  # (review 12) from the project folder, where the new 'fans' was built, never "from there": the folder it refused;
  # (review 13) with the build on the same line every time, so it works on its own, never a bare "sudo ./fans auto"
  grep -q "^To give the fans back now, from the project folder (or restart the Mac):$" "$W/un-out" &&
    grep -q "^  cc -O2 -framework IOKit -o fans fans.c && sudo ./fans auto$" "$W/un-out" &&
    ! grep -q "^  sudo ./fans auto$" "$W/un-out" && SAID="${SAID}back "
  grep -q "installed by the Fan Monitor app\|no fancurve installed by install.sh" "$W/un-out" && SAID="${SAID}not-ours "
  expect "uninstall flow, $1" "rc=$RC calls=$(cat "$W/un-calls" 2>/dev/null | tr '\n' ',') left=$LEFT said=$SAID" "$8"
}
ALL="plist fancurve fans conf data"
S2='saved_powermode_ac=2\nsaved_powermode_battery=-1\nuser_powermode_ac=-1\nuser_powermode_battery=-1\n'
unflow "all fine" "$ALL" "$LEGACY" "$S2" 0 "" "" "rc=0 calls=bootout,fans auto,pmset -c 2, left= said="
# F12: the power mode cannot be put back: the fans have gone back to macOS all the same, before it
unflow "pmset refuses" "$ALL" "$LEGACY" "$S2" 0 "2" "" "rc=1 calls=bootout,fans auto,pmset -c 2, left=plist fancurve fans conf settings history  said=power "
unflow "pmset refuses and the fans do not go back" "$ALL" "$LEGACY" "$S2" 1 "2" "" "rc=1 calls=bootout,fans auto,pmset -c 2, left=plist fancurve fans conf settings history  said=power fans "
unflow "the fans do not go back" "$ALL" "$LEGACY" "$S2" 1 "" "" "rc=1 calls=bootout,fans auto,pmset -c 2, left=fans  said=fans "
# (10 Dec 2026, review) 'fans' missing: the rest goes, and the output says how to give the fans back
unflow "no fans to check them" "plist fancurve conf data" "$LEGACY" "$S2" 0 "" "" "rc=1 calls=bootout,pmset -c 2, left= said=missing back "
# (10 Dec 2026, review) a folder on the way to 'fans' that others can change: 'fans' is not run as root, nor deleted, and
# the output says how to fix that folder (review 6: a symbolic link is replaced, not chowned) and to give the fans back;
# (review 7) nothing in that folder is removed, fancurve included, until it is fixed and uninstall.sh runs again;
# (review 9) and then to delete 'fans' rather than keep what others may have swapped; (review 10) to put a new one
# there and run it again: fancurve, which uninstall.sh never runs, stays for that run (OURS), which gives the fans back
# and removes the rest. The user does what the output says: the folder fixed, 'fans' deleted, a new one put there.
# (review 11) The output builds the new 'fans' as a step of its own before putting it there ("build"), and its first
# line no longer says "removed" while fancurve and 'fans' stay ("stopped": the service, the settings and the history).
unflow "a folder others can write on the way to fans" "$ALL" "$LEGACY" "$S2" 0 "" "" "rc=1 calls=bootout,pmset -c 2, left=fancurve fans  said=unsafe folder purge again build stopped back " unsafe
rm -f "$UNROOT/usr/local/libexec/fans"
unflow "the folder fixed and a new fans, the run after" "= fans" "" "$S2" 0 "" "" "rc=0 calls=bootout,fans auto, left= said="
unflow "a symbolic link on the way to fans" "$ALL" "$LEGACY" "$S2" 0 "" "" "rc=1 calls=bootout,pmset -c 2, left=fancurve fans  said=unsafe link purge again build stopped back " folder-link
# (review 8) the folder is checked with 'fans' missing too: fancurve stays there all the same
unflow "no fans, and a symbolic link on the way" "plist fancurve conf data" "$LEGACY" "$S2" 0 "" "" "rc=1 calls=bootout,pmset -c 2, left=fancurve  said=unsafe link purge again build stopped back " folder-link
# (review 8) with only 'fans' there (not install.sh's), nothing is removed, and the output says so
unflow "only fans left, in a folder others can change" "fans data" "" "$S2" 0 "" "" "rc=1 calls=bootout, left=fans settings history  said=unsafe folder purge again build nothing back " unsafe
# (review 9) nor with only fancurve there: in that folder it proves nothing, so the settings and the history stay;
# (review 10) until the run after the folder is fixed, which finds fancurve in a folder root's alone
unflow "only fancurve left, in a folder others can change" "fancurve data" "" "$S2" 0 "" "" "rc=1 calls=bootout, left=fancurve settings history  said=unsafe folder purge again build nothing back " unsafe
unflow "only fancurve left, the folder fixed and a new fans, the run after" "= fans" "" "$S2" 0 "" "" "rc=0 calls=bootout,fans auto,pmset -c 2, left= said="
# (review 6) in a folder that is root's alone, a 'fans' others could have swapped, or one that is not executable, is
# deleted without being run, so a later run does not stop at it: after a pmset that refuses, that run is "no fans to
# check them", which removes the rest
for how in link owner mode acl; do
  unflow "fans not safe to run as root ($how)" "$ALL" "$LEGACY" "$S2" 0 "" "" "rc=1 calls=bootout,pmset -c 2, left= said=unsafe deleted back " fans-$how
done
unflow "fans not executable" "$ALL" "$LEGACY" "$S2" 0 "" "" "rc=1 calls=bootout,pmset -c 2, left= said=noexec deleted back " fans-noexec
# (review 9) nor one with another name (a hard link), a way to it this check does not see
unflow "fans with another name" "$ALL" "$LEGACY" "$S2" 0 "" "" "rc=1 calls=bootout,pmset -c 2, left= said=unsafe deleted back " fans-hardlink
# (review 8) one that cannot be deleted (a folder) stays, and the output says how to remove it; (review 10) and to put
# a new one there and run it again, which gives the fans back with nothing else left
unflow "fans a folder that cannot be deleted" "$ALL" "$LEGACY" "$S2" 0 "" "" "rc=1 calls=bootout,pmset -c 2, left=fans  said=unsafe again build undeletable back " fans-dir
rm -r "$UNROOT/usr/local/libexec/fans"
unflow "fans a folder removed and a new one, the run after" "= fans" "" "$S2" 0 "" "" "rc=0 calls=bootout,fans auto, left= said="
# (review 7) and the output says nothing else was removed, not "nothing removed"
unflow "fans not safe to run as root, and pmset refuses" "$ALL" "$LEGACY" "$S2" 0 "2" "" "rc=1 calls=bootout,pmset -c 2, left=plist fancurve conf settings history  said=power unsafe deleted else back " fans-owner
# (5 Dec, E4) pmset says yes and changes nothing: the settings, the only copy of the mode, stay
unflow "pmset without effect" "$ALL" "$LEGACY" "$S2" 0 "" "2" "rc=1 calls=bootout,fans auto,pmset -c 2, left=plist fancurve fans conf settings history  said=power "
# (5 Dec, S4) the service of the app: not stopped, nothing deleted; also registered and not running, and loaded without install.sh's plist
unflow "the app's service is running" "data" "$APP" "$S2" 0 "" "" "rc=1 calls= left=settings history  said=not-ours "
unflow "the app's service, with install.sh's files around" "$ALL" "$APP" "$S2" 0 "" "" "rc=1 calls= left=plist fancurve fans conf settings history  said=not-ours "
unflow "nothing of install.sh's" "data" "" "$S2" 0 "" "" "rc=1 calls= left=settings history  said=not-ours "
unflow "loaded without install.sh's plist" "fancurve fans data" "$LEGACY" "$S2" 0 "" "" "rc=1 calls= left=fancurve fans settings history  said=not-ours "
unflow "only fans left by a removal that could not check them" "fans data" "" "$S2" 0 "" "" "rc=0 calls=bootout,fans auto, left=settings history  said="
# uninstall.sh's copies of install.sh's checks, before it runs 'fans' as root: the same text
body() { sed -n "/^$1() /,/^}/p" "$2"; }
for fn in root_only_dir root_only_path; do
  expect "uninstall.sh's $fn is install.sh's" "$(body $fn "$F/uninstall.sh")" "$(body $fn "$F/install.sh")"
done
# (9 Dec 2026) a Mac without High Power: the Automatic a call saved goes back with lowpowermode, then everything goes
S0='saved_powermode_ac=0\nsaved_powermode_battery=-1\nuser_powermode_ac=-1\nuser_powermode_battery=-1\n'
unflow "no High Power" "$ALL" "$LEGACY" "$S0" 0 "" "" "rc=0 calls=bootout,fans auto,pmset -c lowpowermode 0, left= said=" low
unflow "no High Power, pmset refuses" "$ALL" "$LEGACY" "$S0" 0 "0" "" "rc=1 calls=bootout,fans auto,pmset -c lowpowermode 0, left=plist fancurve fans conf settings history  said=power " low
GS="$N${G}lid_guard_saved_powermode_ac=2\nlid_guard_saved_powermode_battery=0\n"
unflow "guard slots, all fine" "$ALL" "$LEGACY" "$GS" 0 "" "" "rc=0 calls=bootout,fans auto,pmset -c 2,pmset -b 0, left= said=" lid-low
unflow "guard slots, pmset refuses" "$ALL" "$LEGACY" "$GS" 0 "0" "" "rc=1 calls=bootout,fans auto,pmset -c 2,pmset -b 0, left=plist fancurve fans conf settings history  said=power " lid-low
LATER_LID_MODES='lid_guard_saved_powermode_ac=0\nlid_saved_powermode_ac=0\n'
unflow "guard slots, later System Settings choice" "$ALL" "$LEGACY" "$LATER_LID_MODES" 0 "" "" "rc=0 calls=bootout,fans auto, left= said=" later-choice
# With pmset -g custom failing, try the saved mode and keep the settings if the write cannot be verified.
for slot in lid_saved_powermode lid_guard_saved_powermode; do
  for pair in ac:-c battery:-b; do
    unflow "no mode read for ${slot}_${pair%%:*}" "$ALL" "$LEGACY" "${slot}_${pair%%:*}=2\n" 0 "" "" \
      "rc=1 calls=bootout,fans auto,pmset ${pair##*:} 2, left=plist fancurve fans conf settings history  said=power " no-mode
  done
done
echo "scripts: $SN checks, $SF failed"
[ $UF = 0 ] && [ $SF = 0 ] || exit 1
