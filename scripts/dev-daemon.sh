#!/bin/sh
# The dev build of fancurve (-DDEV_PROBES) for the owner's tests R6 and R7, beside the installed daemon, which keeps the
# fans: it writes no fan and no Ftst, and has its own files (PROTOCOL.md, "The dev build").
#   scripts/dev-daemon.sh build                 compile build/dev/fancurve-dev (no sudo)
#   sudo scripts/dev-daemon.sh start            run it in the foreground until Ctrl-C; log in /var/log/fancurve-dev.log
#   sudo scripts/dev-daemon.sh trust-app APP    let that build of Fan Monitor send it commands (as install.sh --trust-app)
#   sudo scripts/dev-daemon.sh cmd "LINE"       send one socket command, for example "dev thresholds test"
#   sudo scripts/dev-daemon.sh stop             stop a dev daemon started elsewhere
#   sudo scripts/dev-daemon.sh clean            remove its folders, logs and build
set -eu
PATH=/usr/bin:/bin:/usr/sbin:/sbin; export PATH
DIR=$(cd "$(dirname "$0")/.." && pwd)
BIN="$DIR/build/dev/fancurve-dev"
RUN=/var/run/fancurve-dev
DB=/var/db/fancurve-dev
SETTINGS="/Library/Application Support/fancurve-dev"
LOG=/var/log/fancurve-dev.log
ERR=/var/log/fancurve-dev.err

usage() { sed -n '4,9p' "$0" | sed 's/^# //' >&2; exit 2; }
as_root() { [ "$(id -u)" = 0 ] || { echo "run it with sudo" >&2; exit 1; }; }
running() { pgrep -x fancurve-dev >/dev/null 2>&1; }
# The same requirement install.sh pins: an ad-hoc build by its hash, a signed one by its designated requirement.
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

case "${1:-}" in
  build)
    [ "$#" = 1 ] || usage
    mkdir -p "$DIR/build/dev"
    cc -O2 -Wall -framework IOKit -DDEV_PROBES -o "$BIN" "$DIR/fancurve.c"
    echo "built $BIN; start it with: sudo $0 start"
    ;;
  start)
    [ "$#" = 1 ] || usage
    as_root
    [ -f "$BIN" ] || { echo "no $BIN: run '$0 build' first" >&2; exit 1; }
    ! running || { echo "a fancurve-dev is already running" >&2; exit 1; }
    # It runs as root from a copy only root can change, never from the build folder.
    OWN=$(mktemp -d /var/tmp/fancurve-dev.XXXXXX)
    TAIL=
    stop_tail() { [ -z "$TAIL" ] || { sleep 1; kill "$TAIL" 2>/dev/null || true; TAIL=; }; }  # after the last lines
    trap 'stop_tail; rm -rf "$OWN"' EXIT INT TERM
    install -o root -g wheel -m 755 "$BIN" "$OWN/fancurve-dev"
    echo "fancurve-dev running (Ctrl-C stops it); log: $LOG, stderr: $ERR"
    # The daemon keeps its log under 50 MB, with one .old; tail -F shows it here too, across that change of file.
    : >> "$LOG"
    tail -n 0 -F "$LOG" & TAIL=$!
    "$OWN/fancurve-dev" --log "$LOG" 2>>"$ERR" || true
    ;;
  trust-app)
    [ "$#" = 2 ] && [ -n "$2" ] || usage
    as_root
    req=$(mktemp)
    if ! prepare_requirement "$2" "$req"; then rm -f "$req"; echo "cannot pin this app's code requirement" >&2; exit 1; fi
    install -d -o root -g wheel -m 755 "$SETTINGS"
    install -S -o root -g wheel -m 644 "$req" "$SETTINGS/client-requirement"
    rm -f "$req"
    echo "trusted: $(cat "$SETTINGS/client-requirement")"
    echo "restart the dev daemon to read it"
    ;;
  cmd)
    [ "$#" = 2 ] && [ -n "$2" ] || usage
    printf '%s\n' "$2" | nc -U "$RUN/fancurve.sock"
    ;;
  stop)
    [ "$#" = 1 ] || usage
    as_root
    pkill -TERM -x fancurve-dev || echo "no fancurve-dev running"
    ;;
  clean)
    [ "$#" = 1 ] || usage
    as_root
    ! running || { echo "stop the dev daemon first" >&2; exit 1; }
    rm -rf "$RUN" "$DB" "$SETTINGS" "$DIR/build/dev"
    rm -f "$LOG" "$LOG.old" "$ERR" "$ERR.old"
    echo "removed the dev daemon's folders, logs and build"
    ;;
  *) usage ;;
esac
