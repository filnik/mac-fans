"""Run native leak scans on private fixtures and check repeated post-warm-up observations."""
import contextlib
import os
from pathlib import Path
import re
import signal
import socketserver
import statistics
import subprocess
import sys
import threading
import time


class FakeDaemon(socketserver.StreamRequestHandler):
    def handle(self):
        request = self.rfile.readline(257)
        if request == b"late\n":
            time.sleep(.025)
        reply = b'{"updated":1,"interval":5,"total_watts":0,"processes":[]}\n' if request == b"procs\n" else b"ok\n"
        with contextlib.suppress(BrokenPipeError, ConnectionResetError):
            self.wfile.write(reply)


def run(work, name, args, marker, deadline, env):
    # A timeout includes descendants of this test only, including a stalled fake pmset.
    path = work / (name + ".log")
    with path.open("w") as log:
        proc = subprocess.Popen(["/usr/bin/leaks", "--atExit", "--", *args], env=env, stdout=log,
                                stderr=subprocess.STDOUT, start_new_session=True)
        try:
            rc = proc.wait(deadline)
        except BaseException as error:
            # Every way out, Ctrl-C included: the load is in a session of its own and would go on alone.
            with contextlib.suppress(ProcessLookupError):
                os.killpg(proc.pid, signal.SIGKILL)
            proc.wait()
            if isinstance(error, subprocess.TimeoutExpired):
                raise RuntimeError(f"{name} timed out")
            raise
    output = path.read_text(errors="replace")
    matches = re.findall(r"^Process \d+: (\d+) leaks? for (\d+) total leaked bytes", output, re.M)
    if rc or marker not in output or "FAIL " in output or matches != [("0", "0")]:
        print("\n".join(line for line in output.splitlines() if
                        any(term in line for term in ("FAIL", "leak for", "leaks for", "ROOT LEAK", "error:", "checks,")))[:3500])
        raise RuntimeError(f"{name} failed (status {rc}, see {path})")
    print(f"{name}: 0 leaks", flush=True)
    return output


def flat(output, name, rounds):
    rows = [list(map(int, row.split()[2:])) for row in output.splitlines() if row.startswith("sample " + name + " ")]
    if len(rows) != rounds:
        raise RuntimeError(f"{name}: expected {rounds} samples, got {len(rows)}")
    rows = rows[max(2, len(rows) // 4, 16 if name == "app" else 0):]
    cols = list(zip(*rows))
    labels = ("rss_B", "footprint_B", "fds", "threads", "children")
    print(name, "post-warm-up min..max", " ".join(
        f"{label}={min(col)}..{max(col)}" for label, col in zip(labels, cols[1:])))
    for col in cols[1:]:
        if min(col) < 0:
            raise RuntimeError(f"{name}: missing kernel counter")
    # Compare windows as well as range. The Swift executor can park workers and Foundation faults pages on demand.
    # Memory may only rise over the start: macOS can reclaim pages at any time. Any change in the counts is a signal.
    swift = name == "app"
    window = max(1, len(rows) // 3)
    for label, col, spread, growth in zip(labels, cols[1:], (12<<20 if swift else 2<<20, 8<<20 if swift else 2<<20,
                                                           1 if swift else 0, 4 if swift else 0, 0),
                                          (4<<20 if swift else 1<<20, 3<<20 if swift else 1<<20, 0,
                                           2 if swift else 0, 0)):
        memory = label.endswith("_B")
        base = max(col[:window]) if memory else min(col)
        if max(col) - base > spread or statistics.median(col[-window:]) - statistics.median(col[:window]) > growth:
            start = f" first-window max={base}" if memory else ""
            raise RuntimeError(f"{name}: {label} beyond tolerance: first={col[0]} min={min(col)} max={max(col)} last={col[-1]}{start}")
    if max(cols[-1]) != 0:
        raise RuntimeError(f"{name}: child still present at idle")


def main():
    work = Path(sys.argv[1])
    long = sys.argv[2] == "long"
    rounds, ticks = (960, 16384) if long else (24, 4096)
    env = dict(os.environ, FANCURVE_STATUS=str(work / "run/fancurve.json"), FANCURVE_DB=str(work / "db"),
               FANCURVE_SOCKET=str(work / "fixture.sock"))
    sim = str(work / "sim")
    for args in (["proc-nomem", "1"], ["proc-nomem", "2"], ["peer-no-thread"], ["power-queue"]):
        run(work, "-".join(args), [sim, *args], "0 failed", 30, env)
    for case, name, count in (("soak", "daemon", rounds), ("cli-soak", "cli", rounds)):
        output = run(work, name, [sim, case, str(count)], "0 failed" if name == "daemon" else "cli completed", 600 if long else 60, env)
        flat(output, name, count)
        print(next(line for line in output.splitlines() if line.startswith(("CLI retry:", "active pmset:"))))
    with socketserver.UnixStreamServer(env["FANCURVE_SOCKET"], FakeDaemon) as server:
        thread = threading.Thread(target=server.serve_forever)
        thread.start()
        try:
            output = run(work, "app", [str(work / "app-soak"), str(ticks), "-duringCalls", "off"],
                         f"app completed {ticks} ticks", 300 if long else 60, env)
            flat(output, "app", ticks // 128)
            print([line for line in output.splitlines() if line.startswith("cache ")][-1])
        finally:
            server.shutdown()
            thread.join()


if __name__ == "__main__":
    main()
