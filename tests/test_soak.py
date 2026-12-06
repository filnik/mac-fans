"""The soak runner takes its children with it on every way out. Needs /usr/bin/leaks, like the soak itself."""
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time
import unittest

SIM = Path(__file__).resolve().parents[1] / "sim"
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


if __name__ == "__main__":
    unittest.main()
