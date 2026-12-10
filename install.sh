#!/bin/sh
# Builds, tests and installs fancurve as a system service that starts at boot. Run it with sudo.
# The programs end up in /usr/local/libexec, owned by root: no user process
# can replace the files that then run as root. It also installs 'fans', which uninstall.sh uses to
# check that the fans went back to automatic.
set -e
# Nothing it runs as root comes from a folder in the caller's PATH.
PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH
[ "$(id -u)" = 0 ] || { echo "run it with sudo"; exit 1; }
DIR=$(cd "$(dirname "$0")" && pwd)
LABEL=dev.neednerd.fancurve
LOG=/var/log/fancurve.log
# Only an explicitly named build may send commands to a source installation.
parse_options() {
  trust_app=
  ignore_app=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --ignore-app) ignore_app=1; shift ;;
      --trust-app)
        [ "$#" -ge 2 ] && [ -n "$2" ] && [ -z "$trust_app" ] || return 1
        case "$2" in -*) return 1;; esac
        trust_app=$2; shift 2 ;;
      *) return 1 ;;
    esac
  done
}
parse_options "$@" || { echo "usage: install.sh [--ignore-app] [--trust-app APP]" >&2; exit 2; }

# The service registered by Fan Monitor (SMAppService) has the same label: from here it can be neither stopped nor
# replaced. It is recognised by the program inside an app, or by being loaded without install.sh's plist.
managed_by_app() {  # $1: the output of 'launchctl print system/$LABEL'
  [ -n "$1" ] || return 1
  printf '%s\n' "$1" | grep -Eq '^[[:space:]]*(program|path) = .*\.app/Contents/' && return 0
  [ ! -f /Library/LaunchDaemons/$LABEL.plist ]
}
if managed_by_app "$(launchctl print system/$LABEL 2>/dev/null)"; then
  echo "the running fancurve service is the one installed by the Fan Monitor app: I am not touching it."
  echo "Remove it first from Fan Monitor › Settings › About › Remove, then run install.sh again."
  exit 1
fi
# A registration of the app that launchd has not loaded (waiting for an administrator's approval, or turned off in
# Login Items) does not show in 'launchctl print': macOS keeps it in its list of background items. Installing next to
# it would leave two owners of the label for the day it is allowed.
registered_by_app() {  # $1: the output of 'sfltool dumpbtm'
  printf '%s\n' "$1" | grep -q "Contents/Library/LaunchDaemons/$LABEL.plist"
}
if [ "$ignore_app" = 0 ] && registered_by_app "$(sfltool dumpbtm 2>/dev/null)"; then
  echo "the Fan Monitor app has registered its own fancurve service, not running yet: it waits for approval in"
  echo "System Settings › General › Login Items & Extensions, or it is turned off there."
  echo "Remove it first from Fan Monitor › Settings › About › Remove, then run install.sh again."
  echo "If Fan Monitor is no longer on this Mac the entry is a leftover: sudo ./install.sh --ignore-app"
  exit 1
fi
# codesign can give ad-hoc code a custom designated requirement. Always pin its actual hash.
designated_requirement() {
  info=$(codesign -dvvv -- "$1" 2>&1) && codesign --verify --strict -- "$1" || return 1
  if printf '%s\n' "$info" | grep -qx 'Signature=adhoc'; then
    printf '%s\n' "$info" | sed -nE 's/^CDHash=([[:xdigit:]]{40})$/cdhash H"\1"/p'
  else
    codesign -d -r- -- "$1" 2>/dev/null | sed -n 's/^designated => //p'
  fi
}
prepare_requirement() {
  designated_requirement "$1" > "$2" && [ -s "$2" ] &&
    [ "$(wc -l < "$2")" -eq 1 ] && [ "$(wc -c < "$2")" -lt 2048 ] &&
    csreq -r "$2" -t >/dev/null
}
write_trust() {
  if [ -n "$2" ]; then
    install -S -o root -g wheel -m 644 "$2" "$1/client-requirement"
  else
    rm -f "$1/client-requirement"
  fi
}
# Whoever can change a folder on the way to the programs can swap what launchd runs as root, whatever the owner of
# the last folder. root_only_dir DIR: 0 if DIR is a real folder only root can change; otherwise says why.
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
# root_only_path PATH: the same for every folder from / down to PATH. One that is not there yet is root's to create.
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
# Before anything is built or stopped: a refusal leaves the running service as it is.
if ! why=$(root_only_path /usr/local/libexec); then
  echo "not installing: $why." >&2
  echo "fancurve runs as root from /usr/local/libexec: every folder on the way there must be a real folder, owned by" >&2
  echo "root, that nobody else can write to. Nothing was stopped or changed. Fix that folder (sudo chown root:wheel," >&2
  echo "sudo chmod go-w, sudo chmod -N for an access control list) and run install.sh again." >&2
  exit 1
fi
BUILD=$(mktemp -d)
trap 'rm -rf "$BUILD"' EXIT

prepared=
if [ -n "$trust_app" ]; then
  prepared="$BUILD/client-requirement"
  prepare_requirement "$trust_app" "$prepared" ||
    { echo "cannot pin this app's code requirement" >&2; exit 1; }
fi

cc -DTEST -o "$BUILD/fancurve-test" "$DIR/fancurve.c"
"$BUILD/fancurve-test"
# The service says which version it is (status file): the same numbers as the app, from the one place they live.
VERSION=$(sed -n 's/^VERSION=\([0-9][0-9.]*\).*/\1/p' "$DIR/app/scripts/bundle.sh" 2>/dev/null | head -1)
NUMBER=$(sed -n 's/^BUILD=\([0-9][0-9]*\).*/\1/p' "$DIR/app/scripts/bundle.sh" 2>/dev/null | head -1)
cc -O2 -Wall -framework IOKit -DFANCURVE_VERSION="\"${VERSION:-dev}\"" -DFANCURVE_BUILD="${NUMBER:-0}" -o "$BUILD/fancurve" "$DIR/fancurve.c"
cc -O2 -Wall -framework IOKit -o "$BUILD/fans" "$DIR/fans.c"
plutil -lint "$DIR/$LABEL.plist" >/dev/null
newsyslog -n -f "$DIR/$LABEL.newsyslog.conf" >/dev/null  # syntax of the log rotation

# Stop the version already installed and wait until launchd has really removed it.
launchctl bootout system/$LABEL 2>/dev/null || true
i=0
while launchctl print system/$LABEL >/dev/null 2>&1; do
  i=$((i + 1)); [ $i -gt 30 ] && { echo "the old service does not stop"; exit 1; }
  sleep 0.5
done

install -d -o root -g wheel -m 755 /usr/local/libexec
# History (fixed-size ring files) and settings: only root writes there, everyone reads.
install -d -o root -g wheel -m 755 /var/db/fancurve "/Library/Application Support/fancurve"
write_trust "/Library/Application Support/fancurve" "$prepared"
install -o root -g wheel -m 755 "$BUILD/fancurve" /usr/local/libexec/fancurve
install -o root -g wheel -m 755 "$BUILD/fans" /usr/local/libexec/fans
install -o root -g wheel -m 644 "$DIR/$LABEL.plist" /Library/LaunchDaemons/$LABEL.plist
# Log rotation: one file a day, the last 3 weeks (see the file).
install -o root -g wheel -m 644 "$DIR/$LABEL.newsyslog.conf" /etc/newsyslog.d/$LABEL.conf
if [ -f $LOG ]; then N=$(wc -l < $LOG); else N=0; fi
launchctl bootstrap system /Library/LaunchDaemons/$LABEL.plist
sleep 8
# The log may have been rotated meanwhile (at 10 MB or after 24 hours): then the new lines are the whole file.
if [ -f $LOG ] && [ "$(wc -l < $LOG)" -lt "$N" ]; then N=0; fi
NEW=$(tail -n +$((N + 1)) $LOG 2>/dev/null || true)
if ! launchctl print system/$LABEL 2>/dev/null | grep -q 'state = running'; then
  echo "the service is installed but NOT running. New lines of $LOG:"
  echo "${NEW:-(none)}"
  echo "also look at /var/log/fancurve.err and 'launchctl print system/$LABEL'"
  exit 1
fi
echo "installed and running. New lines of $LOG:"
echo "${NEW:-(none)}"
