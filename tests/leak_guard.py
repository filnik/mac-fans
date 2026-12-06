"""Scan the index, working directory and Git history without printing matched bytes."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import stat
import subprocess
import sys
import tempfile


def run(argv):
    return subprocess.check_output(argv, stderr=subprocess.DEVNULL)


def git(*args):
    return run(["git", *args])


# One reviewed line only. A bare marker is never an exemption.
ALLOW = re.compile(rb"(?<![\w-])leak-guard: allow(?:[ \t]+|:[ \t]*)(?:-[ \t]+)?[A-Za-z0-9]")
SENSITIVE = re.compile(rb"(?:\.env.*|.*\.(?:p12|p8|cer|mobileprovision|keychain.*))\Z", re.I | re.S)
# A public key and a private seed have the same encoded length. Only this public value is exempt.
SPARKLE_PUBLIC_KEY = b"GmHV6BlcejAzeoDD6gID7fcDywLWj4iargkbT+f3fvo="


def sensitive_name(path):
    return SENSITIVE.fullmatch(path.rsplit(b"/", 1)[-1]) is not None


class Rules:
    def __init__(self, user, email, hosts, serial, uuid, extra):
        self.rules = []
        # The literal prefix gate also keeps binary scans cheap. Patterns operate on bytes.
        def add(kind, regex, prefixes, flags=0):
            self.rules.append((kind, re.compile(regex, flags), [p.lower() for p in prefixes]))

        add("private key", rb"-----(?:BEGIN|END) (?:[A-Z0-9]+ )*PRIVATE KEY(?: BLOCK)?-----", [b"private key"])
        # generate_keys -x exports bare base64, 32 bytes (seed) or 96 bytes (legacy key pair).
        add("possible Sparkle signing key", rb"(?<![A-Za-z0-9+/])(?:[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=|"
            rb"[A-Za-z0-9+/]{128})(?![A-Za-z0-9+/=])", [])
        password = rb"(?<![A-Za-z0-9])[a-zA-Z0-9]{4}(?:-[a-zA-Z0-9]{4}){3}(?![a-zA-Z0-9])"
        value = rb"(?P<value>" + password + rb")"
        add("Apple app password", rb"password[^\r\n]{0,80}?(?:\r?\n[ \t]*)?" + value, [b"password"], re.I)
        add("Apple app password", value + rb"[^\r\n]{0,80}?password", [b"password"], re.I)
        add("GitHub token", rb"(?:gh[pousr]_|github_pat_)[a-zA-Z0-9_]{20,}", [b"ghp_", b"gho_", b"ghu_", b"ghs_", b"ghr_", b"github_pat_"])
        add("OpenAI token", rb"sk-(?!ant-)[A-Za-z0-9_-]{20,}", [b"sk-"])
        add("Anthropic token", rb"sk-ant-[a-zA-Z0-9_-]{20,}", [b"sk-ant-"])
        add("AWS key", rb"(?:AKIA|ASIA)[A-Z0-9]{16}", [b"AKIA", b"ASIA"])
        add("Slack token", rb"(?:xox[baprcds]-|xapp-|xoxe[-.])[A-Za-z0-9.-]{10,}", [b"xox", b"xapp-"])
        add("Google token", rb"(?:AIza[A-Za-z0-9_-]{35}|(?:ya29\.|GOCSPX-)[A-Za-z0-9._-]{16,})", [b"AIza", b"ya29.", b"GOCSPX-"])

        if user:
            home = b"/Users/" + user + b"/"
            add("home path", re.escape(home), [home], re.I)
            segment = re.escape(user)
            add("user path segment", rb"(?:(?<=[/\\])" + segment + rb"(?=[/\\]|$|[\s'\"\x00),;:])|"
                rb"(?<![\w./\\-])" + segment + rb"(?=[/\\]))", [user], re.I)
        if email and not email.lower().endswith(b"@users.noreply.github.com"):
            add("Git email", re.escape(email), [email], re.I)
        for kind, values in (("hostname", hosts), ("serial number", [serial]), ("hardware UUID", [uuid]), ("local pattern", extra)):
            for value in set(filter(None, values)):
                add(kind, re.escape(value), [value], 0 if kind == "local pattern" else re.I)

    def matches(self, data, allow=True):
        folded = data.lower()
        findings = set()
        for kind, pattern, prefixes in self.rules:
            if prefixes and not any(prefix in folded for prefix in prefixes):
                continue
            start = 0
            line = 1
            for match in pattern.finditer(data):
                if kind == "possible Sparkle signing key" and match[0] == SPARKLE_PUBLIC_KEY:
                    continue
                position = match.start("value") if "value" in pattern.groupindex else match.start()
                line += data.count(b"\n", start, position)
                start = position
                left = data.rfind(b"\n", 0, start) + 1
                right = data.find(b"\n", match.end())
                if not allow or not ALLOW.search(data, left, len(data) if right < 0 else right):
                    findings.add((line, kind))
        return sorted(findings)


def machine_rules():
    email = subprocess.run(["git", "config", "--get", "user.email"], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if email.returncode not in (0, 1):
        raise RuntimeError("could not read Git configuration")
    hosts = []
    serial = uuid = b""
    if sys.platform == "darwin":
        for key in ("LocalHostName", "ComputerName"):
            item = subprocess.run(["/usr/sbin/scutil", "--get", key], stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
            if item.returncode == 0:
                hosts.append(item.stdout.rstrip(b"\r\n"))
        platform = plistlib.loads(run(["/usr/sbin/ioreg", "-a", "-r", "-d1", "-c", "IOPlatformExpertDevice"]))[0]
        serial = platform["IOPlatformSerialNumber"].encode()
        uuid = platform["IOPlatformUUID"].encode()
    patterns = Path(os.fsdecode(git("rev-parse", "--git-path", "info/leak-patterns").rstrip(b"\n")))
    extra = patterns.read_bytes().splitlines() if patterns.exists() else []
    return Rules(os.environb.get(b"USER", b""), email.stdout.strip(), hosts, serial, uuid, extra)


def visible(path, rules):
    if rules.matches(b"/" + path, allow=False):
        return "[redacted-path-" + hashlib.sha256(path).hexdigest()[:12] + "]"
    return json.dumps(os.fsdecode(path), ensure_ascii=True)[1:-1]


class Scanner:
    def __init__(self, rules):
        self.rules = rules
        self.blocked = False
        self.count = 0
        self.seen = set()

    def report(self, path, number, kind, commit=b""):
        location = visible(path, self.rules)
        if commit:
            location = commit.decode("ascii") + ":" + location
        else:
            location += ":" + str(number)
        message = location + ": " + kind
        if message not in self.seen:
            print(message)
            self.seen.add(message)
            self.count += 1
        if not commit:
            self.blocked = True

    def scan(self, path, data, commit=b""):
        if sensitive_name(path):
            self.report(path, 1, "sensitive filename", commit)
        for _, kind in self.rules.matches(b"/" + path, allow=False):
            self.report(path, 1, kind, commit)
        for number, kind in self.rules.matches(data):
            self.report(path, number, kind, commit)


def tree_bytes(path):
    mode = os.lstat(path).st_mode
    if stat.S_ISLNK(mode):
        return os.readlink(path)
    if not stat.S_ISREG(mode):
        return b""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        return stream.read() if stat.S_ISREG(os.fstat(fd).st_mode) else b""


def scan_staged(scanner):
    for path in filter(None, git("diff", "--cached", "--no-renames", "--name-only", "-z", "--diff-filter=AMT").split(b"\0")):
        scanner.scan(path, git("cat-file", "blob", b":" + path))


def tree_paths():
    # What a commit could hold: tracked files and untracked ones Git does not ignore. A forced add is in the index.
    return sorted(set(filter(None, git("ls-files", "-co", "--exclude-standard", "-z").split(b"\0"))))


def tree_files():
    for path in tree_paths():
        if os.path.lexists(path) and not any(p.is_symlink() for p in Path(os.fsdecode(path)).parents):
            yield path, tree_bytes(path)


def scan_tree(scanner):
    for path, data in tree_files():
        scanner.scan(path, data)


def patch_path(header):
    # With renames disabled, both Git-quoted sides have identical lengths and differ only in a/ versus b/.
    pair = header.removeprefix(b"diff --git ")
    side = pair[(len(pair) + 1) // 2:]
    if side.startswith(b'"'):
        escapes = {ord(c): v for c, v in zip('abtnvfr', b'\a\b\t\n\v\f\r')}
        def unquote(m):
            code = m[1]
            return bytes([int(code, 8) if len(code) == 3 else escapes.get(code[0], code[0])])
        side = re.sub(rb'\\([0-7]{3}|.)', unquote, side[1:-1])
    if not side.startswith(b"b/"):
        raise ValueError("unrecognized Git diff path")
    return side[2:]


def scan_patch(scanner, commit, patch):
    path = None
    submodule = False
    for line in patch.split(b"\n"):
        if line.startswith(b"diff --git "):
            path = patch_path(line)
            scanner.scan(path, b"", commit)
            submodule = False
        elif line in (b"new file mode 160000", b"new mode 160000"):
            submodule = True
        elif path is not None and line.startswith(b"index "):
            fields = line.split()
            oid = fields[1].split(b"..")[1]
            if oid.strip(b"0") and not submodule and fields[-1] != b"160000":
                scanner.scan(path, git("cat-file", "blob", oid), commit)


def nul_fields(stream):
    pending = bytearray()
    while chunk := stream.read(65536):
        fields = chunk.split(b"\0")
        pending.extend(fields[0])
        for field in fields[1:]:
            yield bytes(pending)
            pending = bytearray(field)
    yield bytes(pending)


def scan_history(scanner):
    # NUL delimiters separate commit metadata from the unified patch. Scan changed post-images, including binaries and context outside the hunks.
    args = ["git", "log", "-p", "--all", "--root", "--diff-merges=first-parent", "--no-renames", "--full-index",
            "--no-ext-diff", "--no-textconv", "--no-color", "--src-prefix=a/", "--dst-prefix=b/", "--unified=0",
            "--format=%x00%H%x00%an <%ae>%n%cn <%ce>%n%B%x00"]
    count = 0
    with subprocess.Popen(args, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL) as log:
        fields = nul_fields(log.stdout)
        next(fields)
        for commit in fields:
            if not re.fullmatch(rb"[0-9a-f]{40,64}", commit):
                raise ValueError("unrecognized Git history")
            scanner.scan(b"<commit>", next(fields), commit)
            scan_patch(scanner, commit, next(fields))
            count += 1
        if log.wait():
            raise RuntimeError("could not read Git history")
    return count


def optional_gitleaks(scanner, mode):
    args = {"staged": ["git", "--staged"], "tree": ["dir", "."], "history": ["git", "--log-opts=--all --full-history"]}[mode]
    with tempfile.TemporaryDirectory() as work:
        report = Path(work) / "report.json"
        folder = None
        if mode == "tree":
            # gitleaks reads every file under its folder, ignored ones too: it gets a copy of what a commit could hold,
            # at the same paths, removed with `work`. A link is copied as its text.
            folder = Path(work) / "tree"
            folder.mkdir()
            for path, data in tree_files():
                copy = folder / os.fsdecode(path)
                copy.parent.mkdir(parents=True, exist_ok=True)
                copy.write_bytes(data)
        status = subprocess.run(["gitleaks", *args, "--redact", "--exit-code=7", "--report-format=json",
                                 "--report-path", str(report)], cwd=folder, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        if status.returncode not in (0, 7):
            raise RuntimeError("gitleaks could not complete its scan")
        if status.returncode == 0:
            return
        candidates = set(tree_paths()) if mode == "tree" else None
        for match in json.loads(report.read_bytes()):
            path = os.fsencode(match["File"]).removeprefix(b"./")
            line = int(match["StartLine"])
            commit = match["Commit"].encode() if mode == "history" else b""
            if mode == "tree":
                if path not in candidates:
                    continue
                data = tree_bytes(path)
            else:
                data = git("show", commit + b":" + path)
            lines = data.split(b"\n")
            if 1 <= line <= len(lines) and ALLOW.search(lines[line - 1]):
                continue
            scanner.report(path, line, "gitleaks " + match["RuleID"], commit)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--all", action="store_true")
    args = parser.parse_args()
    scanner = Scanner(machine_rules())
    extra = shutil.which("gitleaks")
    scan_staged(scanner)
    if extra:
        optional_gitleaks(scanner, "staged")
    print(f"leak guard: staged files, {scanner.count} findings")
    if args.all:
        before = scanner.count
        scan_tree(scanner)
        if extra:
            optional_gitleaks(scanner, "tree")
        print(f"leak guard: working tree, {scanner.count - before} additional findings")
        before = scanner.count
        commits = scan_history(scanner)
        if extra:
            optional_gitleaks(scanner, "history")
        print(f"leak guard: {commits} commits, {scanner.count - before} historical findings (advisory)")
    return int(scanner.blocked)


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, RuntimeError, ValueError, KeyError, IndexError, StopIteration, subprocess.SubprocessError) as error:
        # Exceptions can contain private paths, Git object contents or command-line arguments.
        sys.exit("leak guard: scan incomplete (" + type(error).__name__ + ")")
