#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
mode=${1:-short}
case "$mode" in short|long) ;; *) echo "usage: $0 [short|long]" >&2; exit 2 ;; esac
work=$(mktemp -d /tmp/fancurve-soak.XXXXXX)
# Preserve diagnostics on failure.
trap 'if [ "$?" = 0 ]; then rm -rf "$work"; else echo "Soak diagnostics: $work"; fi' EXIT
mkdir "$work/run" "$work/db" "$work/set"
. sim/pmset-fixture.sh
pmset_fake "$work/pmset" "$work"
cc -O1 -g -I. -DRUN_DIR="\"$work/run\"" -DDB_DIR="\"$work/db\"" -DSETTINGS_DIR="\"$work/set\"" \
    -DPMSET="\"$work/pmset\"" -framework IOKit sim/sim.c -o "$work/sim"
bash sim/build-app-soak.sh "$work/app-soak"
if [ "$mode" = long ]; then (cd app && swift test --filter 'ResourceLifetimeTests|HistoryTests|CrashOfferTests'); fi
python3 -B sim/soak.py "$work" "$mode"
