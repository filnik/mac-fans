#!/bin/sh
# Removes the fancurve service installed by install.sh. When it stops, fancurve puts the fans back on automatic; then
# 'fans auto' does it again, before anything else and whatever happens next. Run it with sudo.
# Nothing it runs as root comes from a folder in the caller's PATH. sim/run.sh rewrites this line for its fakes.
PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH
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
if [ $OURS = 0 ] && [ ! -e "$FANS" ] && [ ! -L "$FANS" ]; then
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
# Whoever can change a folder on the way to 'fans', or the file, can swap what runs here as root: install.sh's own
# checks (root_only_dir and root_only_path are copies, which sim/run.sh compares with install.sh's), and the file's.
root_only_dir() {
  if [ -L "$1" ]; then echo "$1 is a symbolic link"; return 1; fi
  if [ ! -d "$1" ]; then echo "$1 is not a folder"; return 1; fi
  meta=$(stat -f '%u %Lp' "$1") || { echo "$1 cannot be read"; return 1; }
  if [ "${meta%% *}" != 0 ]; then echo "$1 is not owned by root"; return 1; fi
  if [ $((0${meta##* } & 022)) != 0 ]; then echo "$1 is writable by its group or by everyone"; return 1; fi
  if ls -lde "$1" | tail -n +2 | grep -Eq ' allow .*(write|append|add_|delete|chown)'; then
    echo "$1 has an access control list that lets somebody else change it"; return 1
  fi
}
root_only_path() {
  case "$1" in /*) ;; *) echo "$1 is not an absolute path"; return 1;; esac
  at=/ rest=${1#/}
  while :; do
    [ -e "$at" ] || [ -L "$at" ] || return 0
    root_only_dir "$at" || return 1
    [ -n "$rest" ] || return 0
    part=${rest%%/*}
    case "$rest" in */*) rest=${rest#*/};; *) rest=;; esac
    case "$part" in ..) echo "$1 is not a plain path"; return 1;; ""|.) ;; *) at=${at%/}/$part;; esac
  done
}
root_only_file() {
  if [ -L "$1" ] || [ ! -f "$1" ]; then echo "$1 is not a plain file"; return 1; fi
  meta=$(stat -f '%u %Lp %l' "$1") || { echo "$1 cannot be read"; return 1; }
  links=${meta##* } meta=${meta% *}
  if [ "${meta%% *}" != 0 ]; then echo "$1 is not owned by root"; return 1; fi
  if [ $((0${meta##* } & 022)) != 0 ]; then echo "$1 is writable by its group or by everyone"; return 1; fi
  if ls -le "$1" | tail -n +2 | grep -Eq ' allow .*(write|append|delete|chown)'; then
    echo "$1 has an access control list that lets somebody else change it"; return 1
  fi
  # Another name for the same file, made before the folder was root's alone, is a way to it that is not checked here
  if [ "$links" != 1 ]; then echo "$1 has other hard links"; return 1; fi
}
# The fans first: they go back to macOS here even if the power mode or the files below fail. A 'fans' that is not
# safe to run as root is not run: in a folder that is root's alone it is deleted, so no later run stops at it. The
# folder is checked first, 'fans' there or not: nothing in it is removed while others can change it (fans_rc 3).
fans_rc=0 fans_why=
if ! fans_why=$(root_only_path "$ROOT/usr/local/libexec"); then fans_rc=3
elif [ ! -e "$FANS" ] && [ ! -L "$FANS" ]; then fans_rc=2 fans_why="it is missing"
elif ! fans_why=$(root_only_file "$FANS"); then fans_rc=4
elif [ ! -x "$FANS" ]; then fans_rc=4 fans_why="it is not executable"
elif ! "$FANS" auto; then fans_rc=1; fi
[ $fans_rc != 4 ] || rm -f "$FANS" 2>/dev/null || fans_rc=5
# fancurve alone, in a folder others can change, proves nothing: the settings and the history stay
[ $fans_rc = 3 ] && [ ! -f "$PLIST" ] && [ ! -f "$ROOT/etc/newsyslog.d/$LABEL.conf" ] && OURS=0
fans_report() {  # $1: what was done so far
  case $fans_rc in
    0) return;;
    1) echo "$1, but the fans do not read as automatic: retry with 'sudo $FANS auto' or restart the Mac"; return;;
    2) echo "$1, but $FANS cannot check the fans: $fans_why.";;
    3) echo "$1, but $FANS cannot check the fans: $fans_why. Nothing there is run as root or removed until it is fixed:"
       case $fans_why in
         *" is a symbolic link") echo "replace that link with a real folder owned by root;";;
         *" is not a folder") echo "put a folder owned by root in its place;";;
         *" cannot be read") echo "check what it is (sudo ls -lde ${fans_why% cannot be read}): a folder owned by root;";;
         *) echo "fix that folder (sudo chown root:wheel, sudo chmod go-w, sudo chmod -N for an access control list);";;
       esac
       # A 'fans' others could have swapped is not run nor kept. fancurve, which this script never runs, stays for the
       # run after (OURS): with a new 'fans' that run gives the fans back, checks them and removes the rest
       echo "then delete $FANS without running it (sudo rm -f $FANS), put a new one there (below) and run uninstall.sh again.";;
    4) echo "$1, but $FANS cannot check the fans: $fans_why. It was deleted without being run.";;
    5) echo "$1, but $FANS cannot check the fans: $fans_why, and it could not be deleted. Check what it is"
       echo "(ls -la $FANS), remove it (sudo rm -r $FANS), put a new one there (below) and run uninstall.sh again.";;
  esac
  if [ $fans_rc = 3 ] || [ $fans_rc = 5 ]; then
    # The run after needs it: built, then put there as install.sh puts it, root's alone, so that run runs it
    echo "The new one, from the project folder: build it, then put it there:"
    echo "  cc -O2 -framework IOKit -o fans fans.c"
    echo "  sudo install -o root -g wheel -m 755 fans $FANS"
  fi
  # A line that works on its own: it builds 'fans' too, whatever was done with the lines above
  echo "To give the fans back now, from the project folder (or restart the Mac):"
  echo "  cc -O2 -framework IOKit -o fans fans.c && sudo ./fans auto"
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
    # Without a call's mode, the one under Stay awake on power's Low Power, then under the closed-lid guard's (fancurve's order).
    lid_saved=
    if [ -z "$saved" ]; then
      for slot in lid_saved_powermode lid_guard_saved_powermode; do
        lid_saved=$(sed -n "s/^${slot}_${src}=\([0-2]\)\$/\1/p" "$1" 2>/dev/null | tail -1)
        [ -z "$lid_saved" ] || break
      done
    fi
    [ -n "$saved$lid_saved" ] || [ "$pending" = 1 ] || continue
    # A known mode other than Low Power belongs to the user. If the read fails, still try the saved mode.
    reading=$(pm_read "$flag")
    key=${reading%% *}
    case "${reading#* }" in
      0|2) ;;
      *) [ -z "$lid_saved" ] || saved=$lid_saved;;
    esac
    [ -n "$saved" ] || [ "$pending" = 1 ] || continue
    # On a source without High Power, use Automatic for mode 2, as fancurve does.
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
  if [ $fans_rc = 4 ]; then echo "nothing else removed, try again"; else echo "nothing removed, try again"; fi
  fans_report "and the service is stopped"
  exit 1
fi
# The lock file stays: removing it would let a second copy start next to one launched by hand. The settings and the
# history go first and install.sh's own files last: after a failure halfway the next run still finds them (OURS).
# Nothing in a folder others can change (fans_rc 3) is removed: fancurve stays there until it is fixed.
if [ $OURS = 1 ] && {
   ! rm -rf "$SETTINGS" "$ROOT/var/db/fancurve" ||
   ! rm -f "$ROOT/var/run/fancurve.json" "$ROOT/var/run/fancurve.json.tmp" "$ROOT/var/run/fancurve.sock" ||
   ! rm -f "$ROOT/etc/newsyslog.d/$LABEL.conf" ||
   { [ $fans_rc != 3 ] && ! rm -f "$ROOT/usr/local/libexec/fancurve"; } ||
   ! rm -f "$PLIST"; }; then
  echo "service stopped, but I could not remove all the files: try again"
  fans_report "and the service is stopped"
  exit 1
fi
if [ $fans_rc != 0 ]; then
  # Without install.sh's files (OURS 0) only 'fans' was there, and it goes only when fans_rc 4 deleted it. With them
  # and a folder others can change (fans_rc 3), fancurve and 'fans' stay there for the run after
  if [ $OURS = 1 ] && [ $fans_rc = 3 ]; then fans_report "service stopped, settings and history removed"
  elif [ $OURS = 1 ]; then fans_report "removed"
  elif [ $fans_rc = 4 ]; then fans_report "nothing else to remove"
  else fans_report "nothing removed"; fi
  exit 1
fi
if ! rm -f "$FANS"; then
  echo "removed, fans on automatic, but $FANS could not be deleted: sudo rm -f $FANS"
  exit 1
fi
echo "removed, fans on automatic. The logs stay in $ROOT/var/log/fancurve.log*"
