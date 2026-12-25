"""The soak runner takes its children with it on every way out and judges its samples. Needs /usr/bin/leaks, like the soak itself."""
import contextlib
import io
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest

SIM = Path(__file__).resolve().parents[1] / "sim"
sys.path.insert(0, str(SIM))
import soak

MB = 1 << 20
# What sim/soak.py does for each load, with a load that only writes its pid and sleeps.
DRIVER = """
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import soak
work = Path(sys.argv[2])
load = "import os, sys, time; open(sys.argv[1], 'w').write(str(os.getpid())); time.sleep(60)"
soak.run(work, "load", [sys.executable, "-c", load, str(work / "pid")], "never", float(sys.argv[3]), dict(soak.os.environ))
"""


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def wait_for(condition, seconds):
    deadline = time.monotonic() + seconds
    while not condition() and time.monotonic() < deadline:
        time.sleep(.02)
    return condition()


class SoakRunnerTests(unittest.TestCase):
    def load_after(self, deadline, interrupt):
        # Returns whether the load is still running two seconds after the runner has gone.
        with tempfile.TemporaryDirectory() as work:
            pid_file = Path(work, "pid")
            driver = subprocess.Popen([sys.executable, "-B", "-c", DRIVER, str(SIM), work, str(deadline)],
                                      stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
            try:
                self.assertTrue(wait_for(lambda: pid_file.exists() and pid_file.read_text().isdigit(), 20), "the load never started")
                load = int(pid_file.read_text())
                group = os.getpgid(load)
                if interrupt:
                    driver.send_signal(signal.SIGINT)
                self.assertNotEqual(driver.wait(20), 0)
                left = not wait_for(lambda: not alive(load), 2)
                if left:
                    os.killpg(group, signal.SIGKILL)
                return left
            finally:
                if driver.poll() is None:
                    driver.kill()

    def test_an_interrupted_soak_leaves_no_load_running(self):
        # Ctrl-C reaches the runner only: the load is in a session of its own.
        self.assertFalse(self.load_after(deadline=60, interrupt=True))

    def test_a_soak_that_times_out_leaves_no_load_running(self):
        self.assertFalse(self.load_after(deadline=3, interrupt=False))

class FlatTests(unittest.TestCase):
    # Made-up samples as the loads print them. A daemon drops 240 of 960 as warm-up, an app 32 of 128.
    def judge(self, name="daemon", **changes):
        rounds, warm = (128, 32) if name == "app" else (960, 240)
        cols = {"rss": [10043392] * (rounds - warm), "footprint": [5882408] * (rounds - warm),
                "fds": [13] * (rounds - warm), "threads": [8] * (rounds - warm), "children": [0] * (rounds - warm)}
        for label, change in changes.items():
            cols[label] = [value + change(i) for i, value in enumerate(cols[label])]
        rows = [[1] * 5] * warm + list(zip(*cols.values()))
        output = "\n".join(f"sample {name} {i} " + " ".join(map(str, row)) for i, row in enumerate(rows))
        with contextlib.redirect_stdout(io.StringIO()):
            soak.flat(output, name, rounds)

    def fails(self, label, name="daemon", **changes):
        with self.assertRaisesRegex(RuntimeError, f"^{name}: {label} ") as caught:
            self.judge(name, **changes)
        return str(caught.exception)

    def test_a_drop_that_stays_passes(self):
        # 25 Dec 2026: macOS reclaimed pages once, 10043392 to 6782976.
        self.judge(rss=lambda i: 6782976 - 10043392 if i >= 318 else 0)
        self.judge(footprint=lambda i: -3 * MB if i >= 318 else 0)

    def test_a_drop_and_a_return_pass(self):
        self.judge(rss=lambda i: -3 * MB if 300 <= i < 400 else 0, footprint=lambda i: -3 * MB if 300 <= i < 400 else 0)

    def test_a_rise_up_to_the_limit_passes_and_one_past_it_fails(self):
        # In the middle window, which the medians do not compare.
        for column, label in (("rss", "rss_B"), ("footprint", "footprint_B")):
            self.judge(**{column: lambda i: 2 * MB if 300 <= i < 400 else 0})
            self.fails(label, **{column: lambda i: 2 * MB + 1 if 300 <= i < 400 else 0})
            self.fails(label, **{column: lambda i: 3 * MB if i >= 318 else 0})

    def test_a_slow_growth_fails_on_the_medians(self):
        # 1.9 MB in all: inside the range limit, past the 1 MB between the first and last windows.
        self.fails("rss_B", rss=lambda i: i * 19 * MB // 7200)
        self.fails("footprint_B", footprint=lambda i: i * 19 * MB // 7200)

    def test_one_fd_more_and_one_fd_fewer_fail_for_the_daemon(self):
        for step in (1, -1):
            self.fails("fds", fds=lambda i: step if i == 300 else 0)
            self.fails("threads", threads=lambda i: step if i == 300 else 0)

    def test_the_app_keeps_its_wider_limits(self):
        spike = lambda size: lambda i: size if 40 <= i < 50 else 0
        self.judge("app", rss=spike(12 * MB), footprint=spike(8 * MB), fds=spike(1), threads=spike(4))
        self.judge("app", fds=spike(-1), threads=spike(-4))
        self.fails("rss_B", "app", rss=spike(12 * MB + 1))
        self.fails("footprint_B", "app", footprint=spike(8 * MB + 1))
        self.fails("fds", "app", fds=spike(2))
        self.fails("threads", "app", threads=spike(-5))

    def test_the_message_names_the_column_and_stays_short(self):
        message = self.fails("footprint_B", footprint=lambda i: 3 * MB if i >= 318 else 0)
        for part in ("first=5882408", "min=5882408", "max=9028136", "last=9028136", "first-window max=5882408"):
            self.assertIn(part, message)
        self.assertLess(len(message), 200)
        self.assertNotIn("first-window", self.fails("fds", fds=lambda i: 1 if i == 300 else 0))


if __name__ == "__main__":
    unittest.main()
