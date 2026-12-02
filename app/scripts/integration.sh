#!/bin/bash
# Runs the app's parsers and commands against the real fancurve loop in the daemon agent's simulator, then renders
# the panel from that live data: scripts/integration.sh [RENDER-FOLDER]. Needs to bind a Unix socket (no sandbox).
set -euo pipefail

PROJECT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
SIM_DIR="${FANCURVE_SIM_DIR:-$PROJECT_DIR/../sim}"
LIVE="$PROJECT_DIR/.build/live"
RENDERS="${1:-/tmp/claude-501/fan-monitor-renders-v2/live}"
rm -rf "$LIVE" && mkdir -p "$LIVE/run" "$LIVE/db" "$LIVE/set"

cat > "$LIVE/pmset" <<EOS
#!/bin/sh
[ "\$1" = -g ] && { echo "Battery Power:"; echo " sleep 1"; echo "AC Power:"; echo " sleep 1"; exit 0; }
exit 0
EOS
chmod +x "$LIVE/pmset"
sed '/^\/\/ --- prove ---/,$d' "$SIM_DIR/sim.c" > "$LIVE/live.c"
cat "$PROJECT_DIR/Tests/Integration/live_main.c" >> "$LIVE/live.c"
cc -O1 -w -I"$PROJECT_DIR/.." -DRUN_DIR="\"$LIVE/run\"" -DDB_DIR="\"$LIVE/db\"" -DSETTINGS_DIR="\"$LIVE/set\"" \
  -DPMSET="\"$LIVE/pmset\"" -framework IOKit -framework CoreFoundation -o "$LIVE/sim" "$LIVE/live.c"

echo 55 > "$LIVE/run/sim_temp"
"$LIVE/sim" &
SIM_PID=$!
trap 'touch "$LIVE/run/sim_stop"; wait $SIM_PID 2>/dev/null || true' EXIT

export FANCURVE_LIVE="$LIVE/run/sim_temp"
export FANCURVE_STATUS="$LIVE/run/fancurve.json" FANCURVE_SOCKET="$LIVE/run/fancurve.sock" FANCURVE_DB="$LIVE/db"
swift test --package-path "$PROJECT_DIR" --filter LiveDaemonTests 2>&1 | grep -E "LIVE|✘|✔|error|Test run"
"$PROJECT_DIR/scripts/preview.sh" "$RENDERS" --live
