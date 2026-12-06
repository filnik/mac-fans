import base64
import os
from pathlib import Path
import plistlib
import re
import subprocess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "app/scripts"))
import appcast


class AppcastTests(unittest.TestCase):
    def setUp(self):
        work = TemporaryDirectory()
        self.addCleanup(work.cleanup)
        directory = Path(work.name)
        self.dmg = directory / "Fan-Monitor-1.0.dmg"
        self.dmg.write_bytes(b"fixture")
        self.feed = directory / "appcast.xml"
        self.info = {"CFBundleShortVersionString": "1.0", "CFBundleVersion": "23",
                     "LSMinimumSystemVersion": "14.0", "SUFeedURL": "https://example.invalid/feed"}
        plist = directory / "Info.plist"
        plist.write_bytes(plistlib.dumps(self.info))
        # Exercise the release format without using the owner's signing key.
        self.signature = base64.b64encode(bytes(64)).decode()
        with patch.object(appcast.subprocess, "check_output", return_value=self.signature) as sign, \
                patch.object(appcast.subprocess, "run") as verify:
            appcast.publish_feed(plist, self.dmg, self.feed, "sign_update")
        sign.assert_called_once_with(["sign_update", "-p", self.dmg], text=True)
        verify.assert_called_once_with(["sign_update", "--verify", self.dmg, self.signature], check=True)

    def test_release_metadata(self):
        item = appcast.ET.parse(self.feed).find("./channel/item")
        ns = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
        self.assertEqual(item.findtext(ns + "version"), "23")
        self.assertEqual(item.findtext(ns + "shortVersionString"), "1.0")
        self.assertEqual(item.findtext(ns + "minimumSystemVersion"), "14.0")
        self.assertEqual(item.find("enclosure").attrib, {
            "url": "https://github.com/filnik/mac-fans/releases/download/v1.0/Fan-Monitor-1.0.dmg",
            "length": "7", "type": "application/octet-stream", ns + "edSignature": self.signature,
        })

    def test_rejects_mismatched_download_or_build(self):
        original = self.feed.read_text()
        for before, after in [('length="7"', 'length="8"'), ("/v1.0/", "/latest/"), (">23<", ">22<")]:
            with self.subTest(field=before), self.assertRaises(ValueError):
                self.feed.write_text(original.replace(before, after))
                appcast.verify(self.feed, self.dmg, self.info, "sign_update")

    def test_propagates_verification_failure(self):
        failure = appcast.subprocess.CalledProcessError(1, "sign_update")
        with patch.object(appcast.subprocess, "run", side_effect=failure), \
                self.assertRaises(appcast.subprocess.CalledProcessError):
            appcast.verify(self.feed, self.dmg, self.info, "sign_update")


class ReleasePairTests(unittest.TestCase):
    def publish(self, adhoc=False, interrupted=False):
        # release.sh's own `publish`, in a folder that already holds the appcast of an older release.
        script = (Path(__file__).resolve().parents[1] / "app/scripts/release.sh").read_text()
        function = re.search(r"^publish\(\) \{\n.*?^\}\n", script, re.M | re.S)[0]
        stop = 'mv() { [[ $1 != */appcast.xml ]] || exit 130; command mv "$@"; }\n' if interrupted else ""
        with TemporaryDirectory() as work:
            out, staging = Path(work, "out"), Path(work, "work")
            for folder, name, text in [(out, "appcast.xml", "older"), (staging, "appcast.xml", "new"), (staging, "new.dmg", "dmg")]:
                folder.mkdir(exist_ok=True)
                (folder / name).write_text(text)
            env = {"PATH": os.environ["PATH"], "ADHOC": str(int(adhoc)), "OUT": str(out), "WORK": str(staging),
                   "DMG": str(staging / "new.dmg"), "FINAL_DMG": str(out / "final.dmg")}
            status = subprocess.run(["bash", "-euc", stop + function + "publish"], env=env).returncode
            self.assertEqual(status, 130 if interrupted else 0)
            self.assertTrue((out / "final.dmg").exists())
            return (out / "appcast.xml").read_text() if (out / "appcast.xml").exists() else None

    def test_a_release_never_leaves_the_new_dmg_with_an_older_appcast(self):
        self.assertEqual(self.publish(), "new")
        # Interrupted between the two moves: a dmg with no appcast, which nobody can publish as a pair.
        self.assertIsNone(self.publish(interrupted=True))
        # An ad-hoc build has another name and no appcast: the one of a real release stays next to its own dmg.
        self.assertEqual(self.publish(adhoc=True), "older")


if __name__ == "__main__":
    unittest.main()
