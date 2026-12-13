#!/bin/bash
# The checks a commit must pass. .githooks/pre-commit runs this; by hand: ./check.sh [--all|--soak]
#   always                         staged leak guard, guard fixtures, daemon units, simulator, fuzz corpus, and a release
#                                  daemon without the dev build's commands
#   fancurve.c or smc.h staged     30 s of fuzzing (fuzz/run.sh)
#   anything under app/ staged     swift build && swift test
#   --all                          also scan the working tree and history, and run every test
#   --soak                         standalone long resource soak, before a release
# The leak guard reads the Git index. Build and runtime tests use the working tree. Nothing here needs sudo or touches the SMC,
# pmset or the installed service; the simulator needs to open a Unix socket.
set -uo pipefail
cd "$(dirname "$0")" || exit 1
T="$(mktemp -d "${TMPDIR:-/tmp}/fancurve-check.XXXXXX")" || exit 1
trap 'rm -rf "$T"' EXIT

ALL=0
case "${1:-}" in
  "") ;;
  --all) ALL=1 ;;
  --soak) bash sim/soak.sh long; exit $? ;;
  *) sed -n '2,8p' "$0"; exit 2 ;;
esac
# Show all redacted locations, including advisory findings on a successful run.
LEAK_FAILED=0
python3 -B tests/leak_guard.py "$@" || LEAK_FAILED=1
if [ "$LEAK_FAILED" = 1 ] && [ "$ALL" = 0 ]; then exit 1; fi

STAGED="$(git diff --cached --name-only --diff-filter=ACMR 2>/dev/null || true)"
staged() { [ $ALL = 1 ] || grep -Eq "$1" <<<"$STAGED"; }

FAILED=""
[ "$LEAK_FAILED" = 0 ] || FAILED=", leak guard"
# step NAME COMMAND...: one line when it passes; when it does not, the lines that say what failed and the end of its output.
step() {
  local name="$1" start=$SECONDS; shift
  printf '%-34s ' "$name"
  if "$@" >"$T/out" 2>&1; then
    echo "ok ($((SECONDS - start)) s)"
  else
    echo "FAILED ($((SECONDS - start)) s)"
    grep -E 'FAIL|Assertion|CHECK FAILED|ERROR: |runtime error|HANG|error:|failures [1-9]|✘.*(recorded an issue|failed)' "$T/out" | head -30 | sed 's/^/    /'
    echo "    ... last lines:"
    tail -12 "$T/out" | sed 's/^/    /'
    FAILED="$FAILED, $name"
  fi
}
unit_tests() { cc -DTEST -Wall -Wextra -o "$T/fancurve-test" fancurve.c && "$T/fancurve-test"; }
# The simulator in a temporary folder of its own, which a run that passes must leave empty: rmdir fails otherwise.
# A failing run keeps its work folder in there and prints it. The name is short: the socket paths must fit in 104 bytes.
simulator() {
  local own
  own="$(mktemp -d "${TMPDIR:-/tmp}/fs.XXXXXX")" || return 1
  TMPDIR="$own" SIM_KEEP= bash sim/run.sh && rmdir "$own"
}
app_tests() { (cd app && swift build && swift test); }
# The release daemon holds none of the dev build's commands, lines or paths (DEV_PROBES, scripts/dev-daemon.sh), and no
# release or install script turns it on.
release_has_no_dev() {
  local pat='fancurve-dev|sleep-refused|dev: |L3 would run' found
  cc -O2 -framework IOKit -o "$T/fancurve-release" fancurve.c && cc -O2 -DDEV_PROBES -framework IOKit -o "$T/fancurve-dev" fancurve.c || return 1
  strings -a "$T/fancurve-dev" | grep -Eq "$pat" || { echo "ERROR: the pattern no longer finds the dev build's strings"; return 1; }
  found=$(strings -a "$T/fancurve-release" | grep -E "$pat") && { echo "ERROR: the release daemon contains: $found"; return 1; }
  found=$(grep -n DEV_PROBES install.sh app/scripts/*.sh) && { echo "ERROR: DEV_PROBES in a release or install script: $found"; return 1; }
  return 0
}

step "leak guard fixtures" python3 -B tests/test_leak_guard.py
step "daemon unit tests" unit_tests
step "simulator (sim/run.sh)" simulator
step "fuzz corpus under ASan/UBSan" bash fuzz/run.sh replay
step "release daemon has no dev probes" release_has_no_dev
if staged '^(fancurve\.c|smc\.h)$'; then step "fuzzing, 30 s" bash fuzz/run.sh fuzz 30; fi
if staged '^(app/|tests/test_appcast\.py$)'; then step "Sparkle appcast fixtures" python3 -B tests/test_appcast.py; fi
if staged '^app/'; then step "app: swift build && swift test" app_tests; fi
if [ "$ALL" = 1 ]; then
  step "soak runner fixtures" python3 -B tests/test_soak.py
  step "native resource soak" bash sim/soak.sh short
fi

# What was tested is the folder: say so when the commit will hold something else.
if [ -n "$STAGED" ]; then
  DIFFER="$(git diff --name-only 2>/dev/null | grep -Fxf <(printf '%s\n' "$STAGED") || true)"
  [ -z "$DIFFER" ] || echo "note: staged files also have unstaged changes. Build tests used the working tree."
fi
if [ -n "$FAILED" ]; then
  echo "check.sh: FAILED: ${FAILED#, }"
  exit 1
fi
echo "check.sh: all passed"
