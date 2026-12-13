#!/bin/bash
# Fuzzing of what fancurve reads as root from other processes (see harness.c). Nothing here touches the SMC, pmset,
# the installed service or a real socket; it needs no sudo. Apple's clang has no libFuzzer, so the fuzzer is driver.c.
#   fuzz/run.sh replay            every committed input once under ASan and UBSan, line and sock also on the dev build
#   fuzz/run.sh fuzz [SECONDS]    fuzz every target on one core, SECONDS in all (default 30); findings in $FUZZ_DIR/out
#   fuzz/run.sh min TARGET FILE   shrink a failing input to FILE.min
#   fuzz/run.sh keep              add what the last fuzz run found to fuzz/corpus, without the inputs that add no coverage
#   fuzz/run.sh cov               line coverage of the parsers by the committed corpus (llvm-cov)
# FUZZ_DIR: where it builds and works (default: a folder in $TMPDIR).
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
B="${FUZZ_DIR:-${TMPDIR:-/tmp}/fancurve-fuzz}"
TARGETS="line sock procs text ring"
export ASAN_OPTIONS="abort_on_error=0:exitcode=67:detect_leaks=0:allocator_may_return_null=1"
export UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=1"
mkdir -p "$B/work" "$B/out"

# build NAME FLAGS...: the harness with fancurve.c inside it, and the driver. The folders are relative: the fuzzer runs in $B/work.
build() {
  local name="$1"; shift
  local flags=(-g -O1 -fno-omit-frame-pointer -fsanitize=address,undefined -fno-sanitize-recover=undefined
               -DRUN_DIR='"run"' -DDB_DIR='"db"' -DSETTINGS_DIR='"set"' -DPMSET='"/usr/bin/false"' "$@")
  cc "${flags[@]}" -Wall -Wextra -Wno-unused-function -Wno-unused-parameter -Wno-missing-field-initializers \
     -c "$HERE/harness.c" -o "$B/$name-harness.o"
  cc -g -O1 -fsanitize=address,undefined -Wall -Wextra -c "$HERE/driver.c" -o "$B/$name-driver.o"
  cc -fsanitize=address,undefined "${@:1}" -framework IOKit -framework CoreFoundation -framework Security \
     "$B/$name-harness.o" "$B/$name-driver.o" -o "$B/$name"
}

case "${1:-}" in
  replay)
    build fuzz -fsanitize-coverage=inline-8bit-counters
    for t in $TARGETS; do "$B/fuzz" replay "$t" "$B/work" "$HERE/corpus/$t"; done
    # the dev build (-DDEV_PROBES, scripts/dev-daemon.sh): its commands through the parser and the socket
    build fuzz-dev -fsanitize-coverage=inline-8bit-counters -DDEV_PROBES
    for t in line sock; do echo "dev build:"; "$B/fuzz-dev" replay "$t" "$B/work" "$HERE/corpus/$t"; done ;;
  fuzz)
    build fuzz -fsanitize-coverage=inline-8bit-counters
    total="${2:-30}"; rc=0
    for pair in line:25 sock:40 procs:17 text:6 ring:12; do
      t="${pair%%:*}"
      "$B/fuzz" run "$t" "$B/work" "$B/out/$t" "$((total * ${pair##*:} / 100))" "$HERE/corpus/$t" || rc=1
    done
    [ $rc = 0 ] || echo "fuzzing found failures: see $B/out"
    exit $rc ;;
  min)
    [ $# -ge 3 ] || { sed -n '2,10p' "$0"; exit 2; }
    build fuzz -fsanitize-coverage=inline-8bit-counters
    "$B/fuzz" min "$2" "$B/work" "$3" ;;
  keep)
    build fuzz -fsanitize-coverage=inline-8bit-counters
    for t in $TARGETS; do
      rm -rf "$B/keep-$t"
      "$B/fuzz" distill "$t" "$B/work" "$B/keep-$t" "$HERE/corpus/$t" "$B/out/$t/corpus"
      # the hand-written seeds keep their names; a found input is added only if it is not one of them
      for f in "$B/keep-$t"/*; do
        dup=0; for s in "$HERE/corpus/$t"/*; do cmp -s "$f" "$s" && { dup=1; break; }; done
        [ $dup = 1 ] || cp "$f" "$HERE/corpus/$t/found-$(basename "$f")"
      done
    done ;;
  cov)
    build cov -fprofile-instr-generate -fcoverage-mapping
    rm -f "$B"/cov-*.profraw
    for t in $TARGETS; do LLVM_PROFILE_FILE="$B/cov-$t-%p.profraw" "$B/cov" replay "$t" "$B/work" "$HERE/corpus/$t" "${@:2}"; done
    xcrun llvm-profdata merge -o "$B/cov.profdata" "$B"/cov-*.profraw
    # the functions that read what another process controls
    xcrun llvm-cov report "$B/cov" -instr-profile="$B/cov.profdata" -show-functions "$HERE/../fancurve.c" 2>/dev/null |
      sed -E 's/^[A-Za-z_.]+\.c://' | grep -E '^(Name|request_scan|parse_uint|parse_command|command_refusal|command|client_|serve|peer_|job_|response_ok|java_hint|claude_name|proc_label|minute_|procs_json|procs_reply|procs_pack|json_string|utf8_len|status_json|resp_|name_cpu|top_procs|settings_|parse_powermode|ring_|events_last|event_unpack|TOTAL)' ;;
  *) sed -n '2,10p' "$0"; exit 2 ;;
esac
