#!/bin/sh
# Removes the fancurve service installed by install.sh. When it stops, fancurve puts the fans back on automatic; then
# 'fans auto' does it again, before anything else and whatever happens next. Run it with sudo.
[ "$(id -u)" = 0 ] || { echo "run it with sudo"; exit 1; }
LABEL=dev.neednerd.fancurve
ROOT=  # empty: this Mac. sim/run.sh runs a copy of this script against a folder of its own
FANS=$ROOT/usr/local/libexec/fans
PLIST=$ROOT/Library/LaunchDaemons/$LABEL.plist
# The service registered by Fan Monitor (SMAppService) has the same label, settings and history: it is the app's to
# remove. Recognised as in install.sh: the program inside an app, or loaded without install.sh's plist.
managed_by_app() {  # $1: the output of 'launchctl print system/$LABEL'
  [ -n "$1" ] || return 1
  printf '%s\n' "$1" | grep -Eq '^[[:space:]]*(program|path) = .*\.app/Contents/' && return 0
  [ ! -f "$PLIST" ]
}
if managed_by_app "$(launchctl print system/$LABEL 2>/dev/null)"; then
  echo "the running fancurve service is the one installed by the Fan Monitor app: I am not touching it."
  echo "Remove it from Fan Monitor › Settings › About › Remove."
  exit 1
fi
# What install.sh put here. Without it the settings and the history are not ours to delete: the app's service may be
# registered and not running. With only 'fans' left (a removal that could not check the fans) just the fans are done.
OURS=0
if [ -f "$PLIST" ] || [ -x "$ROOT/usr/local/libexec/fancurve" ] || [ -f "$ROOT/etc/newsyslog.d/$LABEL.conf" ]; then OURS=1; fi
if [ $OURS = 0 ] && [ ! -x "$FANS" ]; then
  echo "no fancurve installed by install.sh on this Mac: nothing removed."
  echo "If the service comes from the Fan Monitor app, remove it from Fan Monitor › Settings › About › Remove."
  exit 1
fi
launchctl bootout system/$LABEL 2>/dev/null
i=0
while launchctl print system/$LABEL >/dev/null 2>&1; do
  i=$((i + 1)); [ $i -gt 30 ] && { echo "the service does not stop: nothing removed, try again"; exit 1; }
  sleep 0.5
done
# The fans first: they go back to macOS here even if the power mode or the files below fail.
fans_rc=0
if [ ! -x "$FANS" ]; then fans_rc=2; elif ! "$FANS" auto; then fans_rc=1; fi
fans_report() {  # $1: what was done so far
  case $fans_rc in
    1) echo "$1, but the fans do not read as automatic: retry with 'sudo $FANS auto' or restart the Mac";;
    2) echo "$1, but $FANS is missing to check the fans. From the project folder:"
       echo "  cc -O2 -framework IOKit -o fans fans.c && sudo ./fans auto";;
  esac
}
# If fancurve had changed the power mode, put it back: once the settings are removed nobody would know it any more.
# fancurve does it itself when it stops; this is for when it could not (killed, pmset refused).
SETTINGS="$ROOT/Library/Application Support/fancurve"
# pm_read FLAG: the key and the power mode pmset reports now for that source (-c charger, -b battery), read as fancurve's
# parse_powermode reads them: "powermode 0|1|2" on a Mac with High Power, "lowpowermode 0|1" on one without (0
# Automatic, 1 Low Power: the same numbers). Any powermode line, whatever its value, means powermode and never
# lowpowermode's value; the last line with a value read wins, a value read as C's %d reads it ("+1", "01", "1x" are 1).
# With neither, "powermode" and no mode: the key it always used.
pm_read() {
  pmset -g custom 2>/dev/null | awk -v flag="$1" '
    function num(s) { return match(s, /^[+-]?[0-9]+/) ? substr(s, 1, RLENGTH) + 0 : -1 }
    /^[^ \t]/ { here = ($0 == (flag == "-c" ? "AC Power:" : "Battery Power:")) }
    here && $1 == "powermode" { any = 1; n = num($2); if (n >= 0 && n <= 2) pm = n }
    here && $1 == "lowpowermode" { n = num($2); if (n == 0 || n == 1) low = n }
    END { if (!any && low != "") print "lowpowermode " low; else print "powermode " pm }'
}
# pm_now FLAG: the power mode alone; nothing if pmset reports none.
pm_now() { pm_read "$1" | awk '{ print $2 }'; }
# pm_set FLAG KEY MODE: sets the mode with the key that source has and reads it back. pmset can exit with 0 and leave the
# mode as it was. High Power with lowpowermode is never written: it fails, as a refusal would.
pm_set() {
  [ "$2" = powermode ] || [ "$3" != 2 ] || return 1
  pmset "$1" "$2" "$3" && [ "$(pm_now "$1")" = "$3" ]
}
# Recover a call restore or an unconfirmed command. A confirmed user mode already belongs to macOS.
restore_power_modes() {
  for pair in ac:-c battery:-b; do
    user=$(sed -n "s/^user_powermode_${pair%%:*}=\([0-2]\)\$/\1/p" "$1" 2>/dev/null | head -1)
    saved=$(sed -n "s/^saved_powermode_${pair%%:*}=\([0-2]\)\$/\1/p" "$1" 2>/dev/null | head -1)
    src=${pair%%:*} flag=${pair##*:}
    # Old profile snapshots are superseded by the choice migrated by fancurve.
    case "$(sed -n "s/^profile_${src}=//p" "$1" 2>/dev/null | tail -1)" in low-power|high-power) saved=;; esac
    pending=$(sed -n "s/^pending_powermode_${src}=//p" "$1" 2>/dev/null | tail -1)
    [ -n "$saved" ] || [ "$pending" = 1 ] || continue
    # The key this source has, read once. No High Power here (only lowpowermode): a 2 is Automatic, the nearest mode,
    # as fancurve plans it (fit_mode).
    key=$(pm_read "$flag"); key=${key%% *}
    [ "$key" = lowpowermode ] && { [ "$user" != 2 ] || user=0; [ "$saved" != 2 ] || saved=0; }
    [ -n "$user" ] && pm_set "$flag" "$key" "$user" && continue
    [ -n "$user" ] && echo "the power mode chosen ($pair, powermode $user) is not in effect: pmset did not take it"
    [ -z "$saved" ] && continue  # nothing found before: a choice pmset refuses is dropped, as fancurve does
    if ! pm_set "$flag" "$key" "$saved"; then
      echo "service stopped, but I could not put the power mode back ($pair, powermode $saved):"
      return 1
    fi
  done
}
# If it cannot, it stops before removing the settings, the only place where it is written: run it again.
if [ $OURS = 1 ] && ! restore_power_modes "$SETTINGS/settings"; then
  echo "nothing removed, try again"
  fans_report "and the service is stopped"
  exit 1
fi
# The lock file stays: removing it would let a second copy start next to one launched by hand. The settings and the
# history go first and install.sh's own files last: after a failure halfway the next run still finds them (OURS).
if [ $OURS = 1 ] && {
   ! rm -rf "$SETTINGS" "$ROOT/var/db/fancurve" ||
   ! rm -f "$ROOT/var/run/fancurve.json" "$ROOT/var/run/fancurve.json.tmp" "$ROOT/var/run/fancurve.sock" ||
   ! rm -f "$ROOT/etc/newsyslog.d/$LABEL.conf" "$ROOT/usr/local/libexec/fancurve" "$PLIST"; }; then
  echo "service stopped, but I could not remove all the files: try again"
  fans_report "and the service is stopped"
  exit 1
fi
if [ $fans_rc != 0 ]; then
  fans_report "removed"
  exit 1
fi
rm -f "$FANS"
echo "removed, fans on automatic. The logs stay in $ROOT/var/log/fancurve.log*"
