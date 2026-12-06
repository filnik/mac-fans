#!/bin/bash
# Passive observation of the running processes. Usage: soak.sh [interval_minutes [samples [output.csv]]]
set -euo pipefail
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cc -O2 -I "$(dirname "$0")/../../sim" -x c -o "$work/read-counters" - <<'C'
#include <stdio.h>
#include "resources.h"
int main(int argc, char **argv) {
  if (argc != 2) return 2;
  struct resource_sample sample = resource_sample_pid(atoi(argv[1]));
  printf("%lld %d\n", sample.footprint, sample.fds);
}
C
python3 - "$work/read-counters" "$@" <<'PY'
import argparse
import csv
from datetime import datetime, timezone
import math
import os
import subprocess
import time

parser = argparse.ArgumentParser(description="Sample Fan Monitor and fancurve without attaching to either process.")
parser.add_argument("minutes", type=float, nargs="?", default=5)
parser.add_argument("samples", type=int, nargs="?", default=289)
parser.add_argument("csv", nargs="?", default="fan-monitor-" + datetime.now().strftime("%Y%m%d-%H%M%S") + ".csv")
import sys
probe = sys.argv[1]
args = parser.parse_args(sys.argv[2:])
if not math.isfinite(args.minutes) or args.minutes <= 0 or args.samples < 2:
    parser.error("use a positive interval and at least two samples")

def ps(pid):
    row = subprocess.run(["ps", "-p", pid, "-o", "lstart=", "-o", "rss="], text=True, capture_output=True)
    return row.stdout.strip().rsplit(None, 1) if row.returncode == 0 else []

# Track the first and last readable value per counter and process lifetime.
spans = {}
with open(args.csv, "x", newline="") as output:
    writer = csv.writer(output)
    writer.writerow(["utc", "process", "pid", "started", "footprint_bytes", "rss_bytes", "fds"])
    print(f"Sampling into {args.csv}. Ctrl-C prints the rates observed so far.", flush=True)
    try:
        for i in range(args.samples):
            for name, uid in (("FanMonitor", os.getuid()), ("fancurve", 0)):
                lookup = subprocess.run(["pgrep", "-x", "-u", str(uid), name], text=True, capture_output=True)
                if lookup.returncode not in (0, 1):
                    raise RuntimeError(lookup.stderr)
                stamp = datetime.now(timezone.utc).isoformat(timespec="seconds")
                if not lookup.stdout.strip():
                    writer.writerow([stamp, name, "", "", "", "", ""])
                for pid in lookup.stdout.split():
                    before = ps(pid)
                    if len(before) != 2:
                        continue
                    size, fds = map(int, subprocess.check_output([probe, pid], text=True).split())
                    after = ps(pid)
                    if len(after) != 2 or before[0] != after[0]:
                        continue
                    rss = int(after[1]) * 1024
                    writer.writerow([stamp, name, pid, before[0], size if size >= 0 else "", rss, fds if fds >= 0 else ""])
                    now = time.monotonic()
                    for metric, value in (("footprint_bytes", size), ("rss_bytes", rss), ("fds", fds)):
                        if value < 0:
                            continue
                        series = spans.setdefault((name, pid, before[0], metric), [(now, value), (now, value)])
                        series[1] = (now, value)
            output.flush()
            if i + 1 < args.samples:
                time.sleep(args.minutes * 60)
    except KeyboardInterrupt:
        pass
    rates = 0
    for (name, pid, _, metric), ((start, first), (end, last)) in spans.items():
        if end > start:
            print(f"{name} pid={pid} {metric}: {(last-first)*86400/(end-start):+.2f}/day")
            rates += 1
    if not rates:
        print("No process lifetime had two readable samples.")
PY
