"""Public, invented credentials. No fixture reads or contains a real credential."""
import contextlib
import io
import json
import os
from pathlib import Path
import shutil
import tempfile
import unittest
from unittest.mock import patch
import subprocess

import leak_guard as guard


class GuardTests(unittest.TestCase):
    def setUp(self):
        self.rules = guard.Rules(b"tester", b"sample@example.invalid", [b"Mock-Mac", b"Mock Computer"],
                                 b"DUMMY-SERIAL", b"DUMMY-UUID", [b"custom[1]"])

    def test_credentials_and_each_reviewed_line(self):
        fixtures = {
            "private key": [b"-----BEGIN OPENSSH PRIVATE KEY-----", b"-----BEGIN ENCRYPTED PRIVATE KEY-----"],  # leak-guard: allow invented headers
            "Apple app password": [b"password = abcd-abcd-abcd-abcd", b"abcd-abcd-abcd-abcd # notary password"],  # leak-guard: allow invented password
            "GitHub token": [prefix + b"A" * 36 for prefix in (b"ghp_", b"ghs_", b"gho_", b"ghu_", b"ghr_", b"github_pat_")],
            "OpenAI token": [b"sk-" + b"X" * 48, b"sk-proj-" + b"x_" * 24],
            "Anthropic token": [b"sk-ant-api03-" + b"x_" * 24],
            "AWS key": [prefix + b"A" * 16 for prefix in (b"AKIA", b"ASIA")],
            "Slack token": [b"xoxb-" + b"1234567890-" * 2 + b"x" * 24, b"xapp-1-" + b"X" * 24],
            "Google token": [b"AIza" + b"X" * 35, b"ya29." + b"X" * 32, b"GOCSPX-" + b"X" * 32],
            "Git email": [b"SAMPLE@example.invalid"],
            "home path": [b"/Users/tester/file"],
            "user path segment": [b"test/tester/file", b"./tester", b"tester/file"],
            "hostname": [b"Mock-Mac", b"mock computer"],
            "serial number": [b"DUMMY-SERIAL"], "hardware UUID": [b"DUMMY-UUID"], "local pattern": [b"custom[1]"],
        }
        for kind, samples in fixtures.items():
            for sample in samples:
                with self.subTest(kind=kind):
                    self.assertIn((2, kind), self.rules.matches(b"ok\n" + sample))
                    self.assertFalse(self.rules.matches(sample + b" # leak-guard: allow synthetic fixture"))
                    self.assertTrue(self.rules.matches(sample + b" # leak-guard: allow"))
                    self.assertTrue(self.rules.matches(b"# leak-guard: allow reviewed sample\n" + sample))
        self.assertFalse(self.rules.matches(b"tester wrote /tester2 and sample@users.noreply.github.com"))
        noreply = guard.Rules(b"", b"123+sample@users.noreply.github.com", [], b"", b"", [])
        self.assertFalse(noreply.matches(b"123+sample@users.noreply.github.com"))

    def test_other_path_terminators_and_app_password_on_next_line(self):
        for path in (b"(/private/tester)", b"\\local\\tester\\folder"):
            self.assertIn((1, "user path segment"), self.rules.matches(path))
        field = b'password:\n  abcd-abcd-abcd-abcd'  # leak-guard: allow invented password
        self.assertIn((2, "Apple app password"), self.rules.matches(field))
        self.assertFalse(self.rules.matches(field + b" # leak-guard: allow synthetic fixture"))

    def test_sensitive_filenames_and_ignores(self):
        for name in (".env", ".env.local", "fake.p12", "fake.p8", "fake.cer", "fake.mobileprovision",
                     "fake.keychain", "fake.keychain-db"):
            with self.subTest(name=name):
                self.assertTrue(guard.sensitive_name(os.fsencode("folder/" + name)))
                self.assertEqual(guard.run(["git", "check-ignore", "--no-index", "--", name]).strip(), name.encode())
        for path in ("example.dmg", ".build/object", "dist/package", "notary-result.json"):
            self.assertTrue(guard.run(["git", "check-ignore", "--no-index", "--", path]).strip())

    def test_username_as_a_top_level_filename(self):
        with contextlib.redirect_stdout(io.StringIO()) as output:
            scanner = guard.Scanner(self.rules)
            scanner.scan(b"tester", b"")
        self.assertTrue(scanner.blocked)
        self.assertIn("user path segment", output.getvalue())
        self.assertNotIn("tester", output.getvalue())

    def test_index_bytes_and_redaction(self):
        secret = b"custom[1]"
        name = b"sub/custom[1].txt"
        with patch.object(guard, "git", side_effect=[name + b"\0", b"safe\n" + secret + b"\n"]), \
             contextlib.redirect_stdout(io.StringIO()) as output:
            scanner = guard.Scanner(self.rules)
            guard.scan_staged(scanner)
            self.assertTrue(scanner.blocked)
        report = output.getvalue()
        self.assertIn(":2: local pattern", report)
        self.assertNotIn(secret.decode(), report)

    def test_sparkle_export_in_staged_bytes(self):
        import base64
        for size in (32, 96):
            sample = base64.b64encode(bytes(range(size)))
            for content in (sample, b"key='" + sample + b"'"):
                with patch.object(guard, "git", side_effect=[b"notes\x00", content]), \
                        contextlib.redirect_stdout(io.StringIO()) as output:
                    scanner = guard.Scanner(self.rules)
                    guard.scan_staged(scanner)
                self.assertTrue(scanner.blocked)
                self.assertEqual(output.getvalue(), "notes:1: possible Sparkle signing key\n")
        self.assertFalse(self.rules.matches(guard.SPARKLE_PUBLIC_KEY))

    def test_binary_and_history(self):
        sha = b"a" * 40
        diff = (b'diff --git a/example b/example\nindex ' + b'0'*40 + b'..' + b'1'*40 +
                b' 100644\n--- a/example\n+++ b/example\n@@ -0,0 +1 @@\n+custom[1]\n')
        with contextlib.redirect_stdout(io.StringIO()) as output:
            scanner = guard.Scanner(self.rules)
            with patch.object(guard, "git", return_value=b"custom[1]\n"):
                guard.scan_patch(scanner, sha, diff)
            scanner.scan(b"file.bin", b"\x00DUMMY-SERIAL\x00")
        report = output.getvalue()
        self.assertIn(sha.decode() + ":example: local pattern", report)
        self.assertIn("file.bin:1: serial number", report)
        self.assertNotIn("DUMMY-SERIAL", report)
        self.assertNotIn("custom[1]", report)

    def test_context_from_previous_commit(self):
        # The label was added to an existing value, so the added patch lines alone are insufficient.
        diff = (b'diff --git a/example b/example\nindex ' + b'0'*40 + b'..' + b'1'*40 +
                b' 100644\n@@ -0,0 +1 @@\n+password:\n')
        blob = b"password:\n abcd-abcd-abcd-abcd"  # leak-guard: allow invented password
        with patch.object(guard, "git", return_value=blob), contextlib.redirect_stdout(io.StringIO()) as out:
            scanner = guard.Scanner(self.rules)
            guard.scan_patch(scanner, b"a" * 40, diff)
        self.assertIn(":example: Apple app password", out.getvalue())
        self.assertFalse(scanner.blocked)

    def test_historical_name_and_metadata_are_advisory(self):
        with contextlib.redirect_stdout(io.StringIO()):
            scanner = guard.Scanner(self.rules)
            scanner.scan(b".env.local", b"", commit=b"a" * 40)
            scanner.scan(b"<commit>", b"sample@example.invalid", commit=b"a" * 40)
            self.assertFalse(scanner.blocked)
            self.assertEqual(scanner.count, 2)

    def test_optional_scanner_respects_reviewed_lines_and_redacts_its_report(self):
        def fake_scan(args, **kwargs):
            self.assertIn("--staged", args)
            self.assertIn("--redact", args)
            payload = [{"File": "sample", "StartLine": n, "RuleID": "fixture", "Secret": "hidden-test-value"}
                       for n in (1, 2)]
            Path(args[args.index("--report-path") + 1]).write_text(json.dumps(payload))
            return subprocess.CompletedProcess(args, 7)
        data = b"example # leak-guard: allow synthetic fixture\nexample"
        with patch.object(guard.subprocess, "run", side_effect=fake_scan), patch.object(guard, "git", return_value=data), \
             contextlib.redirect_stdout(io.StringIO()) as output:
            scanner = guard.Scanner(self.rules)
            guard.optional_gitleaks(scanner, "staged")
        self.assertTrue(scanner.blocked)
        self.assertEqual(output.getvalue(), "sample:2: gitleaks fixture\n")

    def test_history_paths_with_spaces_and_control_bytes(self):
        self.assertEqual(guard.patch_path(b'diff --git a/a b/file b/a b/file'), b'a b/file')
        self.assertEqual(guard.patch_path(br'diff --git "a/a\tb" "b/a\tb"'), b'a\tb')

    def test_tracked_directory_replaced_by_a_symlink(self):
        with tempfile.TemporaryDirectory() as work:
            folder = Path(work)
            outside = folder / "outside"
            outside.mkdir()
            (outside / "tracked").write_bytes(b"custom[1]")
            (folder / "link").symlink_to(outside, target_is_directory=True)
            with patch.object(guard, "git", return_value=os.fsencode(folder / "link/tracked") + b"\0"), \
                 contextlib.redirect_stdout(io.StringIO()):
                scanner = guard.Scanner(self.rules)
                guard.scan_tree(scanner)
            self.assertFalse(scanner.blocked)

    def test_tree_scan_reads_only_what_could_be_committed(self):
        # The tree scan used to read ignored files too, so a build cache holding local paths failed every run.
        clean = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        before = os.getcwd()
        with tempfile.TemporaryDirectory() as work, patch.dict(os.environ, clean, clear=True):
            try:
                os.chdir(work)
                guard.run(["git", "init", "-q"])
                Path(".gitignore").write_text("cache/\n")
                Path("cache").mkdir()
                Path("cache/object").write_bytes(b"custom[1]")
                with contextlib.redirect_stdout(io.StringIO()):
                    ignored = guard.Scanner(self.rules)
                    guard.scan_tree(ignored)
                    Path(".gitignore").write_text("")
                    untracked = guard.Scanner(self.rules)
                    guard.scan_tree(untracked)
                    # A forced add is in the index: checked like any tracked file.
                    Path(".gitignore").write_text("cache/\n")
                    guard.run(["git", "add", "-f", "cache/object"])
                    forced = guard.Scanner(self.rules)
                    guard.scan_tree(forced)
            finally:
                os.chdir(before)
        self.assertFalse(ignored.blocked)
        self.assertTrue(untracked.blocked)
        self.assertTrue(forced.blocked)

    def test_optional_scanner_skips_ignored_tree_files(self):
        def fake_scan(args, **kwargs):
            payload = [{"File": name, "StartLine": 1, "RuleID": "fixture"} for name in ("./cache/object", "source")]
            Path(args[args.index("--report-path") + 1]).write_text(json.dumps(payload))
            return subprocess.CompletedProcess(args, 7)
        with patch.object(guard.subprocess, "run", side_effect=fake_scan), patch.object(guard, "git", return_value=b"source\0"), \
             patch.object(guard, "tree_bytes", return_value=b"example"), contextlib.redirect_stdout(io.StringIO()) as output:
            scanner = guard.Scanner(self.rules)
            guard.optional_gitleaks(scanner, "tree")
        self.assertEqual(output.getvalue(), "source:1: gitleaks fixture\n")

    @contextlib.contextmanager
    def tree_with_an_ignored_marker(self, marker):
        # A repository where `source` could be committed, cache/object is ignored and a committable link points at it.
        clean = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
        before = os.getcwd()
        with tempfile.TemporaryDirectory() as work, patch.dict(os.environ, clean, clear=True):
            try:
                os.chdir(work)
                guard.run(["git", "init", "-q"])
                Path(".gitignore").write_text("cache/\n")
                Path("cache").mkdir()
                Path("cache/object").write_bytes(marker)
                Path("source").write_bytes(marker)
                Path("link").symlink_to("cache/object")
                yield
            finally:
                os.chdir(before)

    def test_optional_scanner_is_given_only_what_could_be_committed(self):
        # gitleaks reads every file under its folder (6 Dec, L01). It used to get the working tree, ignored files
        # included, and only its report was filtered.
        real, seen = subprocess.run, []
        def fake_scan(args, **kwargs):
            if args[0] != "gitleaks":
                return real(args, **kwargs)
            folder = Path(kwargs.get("cwd") or os.getcwd(), args[2])
            for file in sorted(p for p in folder.rglob("*") if p.is_file()):
                if b"example" in file.read_bytes():
                    seen.append(file.relative_to(folder).as_posix())
            payload = [{"File": name, "StartLine": 1, "RuleID": "fixture"} for name in seen]
            Path(args[args.index("--report-path") + 1]).write_text(json.dumps(payload))
            fake_scan.folder = folder
            return subprocess.CompletedProcess(args, 7)
        with self.tree_with_an_ignored_marker(b"example"), patch.object(guard.subprocess, "run", side_effect=fake_scan), \
             contextlib.redirect_stdout(io.StringIO()) as output:
            scanner = guard.Scanner(self.rules)
            guard.optional_gitleaks(scanner, "tree")
            self.assertEqual(seen, ["source"])
            # The copy it read is gone.
            self.assertFalse(fake_scan.folder.exists())
        self.assertEqual(output.getvalue(), "source:1: gitleaks fixture\n")

    @unittest.skipUnless(shutil.which("gitleaks"), "gitleaks is not installed")
    def test_gitleaks_itself_finds_nothing_in_an_ignored_file(self):
        real, found = subprocess.run, []
        def recording(args, **kwargs):
            status = real(args, **kwargs)
            if args[0] == "gitleaks" and status.returncode == 7:
                found.extend(match["File"] for match in json.loads(Path(args[args.index("--report-path") + 1]).read_bytes()))
            return status
        with self.tree_with_an_ignored_marker(b"leak-canary-0001"), tempfile.TemporaryDirectory() as extra:
            config = Path(extra, "rules.toml")
            config.write_text('[[rules]]\nid = "fixture"\nregex = \'\'\'leak-canary-[0-9]+\'\'\'\n')
            with patch.dict(os.environ, {"GITLEAKS_CONFIG": str(config)}), patch.object(guard.subprocess, "run", side_effect=recording), \
                 contextlib.redirect_stdout(io.StringIO()) as output:
                guard.optional_gitleaks(guard.Scanner(self.rules), "tree")
        self.assertEqual(found, ["source"])
        self.assertEqual(output.getvalue(), "source:1: gitleaks fixture\n")

    def test_untracked_and_symlink_content(self):
        with tempfile.TemporaryDirectory() as work:
            folder = Path(work)
            (folder / "target").write_bytes(b"custom[1]")
            (folder / "link").symlink_to("target")
            self.assertEqual(guard.tree_bytes(os.fsencode(folder / "link")), b"target")
            self.assertEqual(guard.tree_bytes(os.fsencode(folder / "target")), b"custom[1]")


if __name__ == "__main__":
    unittest.main()
