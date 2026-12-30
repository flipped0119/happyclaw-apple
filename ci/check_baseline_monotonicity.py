#!/usr/bin/env python3
"""Compare a trusted base baseline with the checked-out tree, from the repo root."""
import argparse
from pathlib import Path
import re
import stat
import subprocess
import sys
import tempfile
import unittest

# Keep independent of PR code. Match FILE_CAP, wc -l and IF_OS_REGEX in the guard.
FILE_CAP = 800
IF_OS = re.compile(rb"^\s*#(?:else)?if\s+(?:.*[^A-Za-z0-9_])?os\(")


def parse(text, source):
    entries = {}
    for number, line in enumerate(text.split("\n"), 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        match = re.fullmatch(r"[ \t]*(metric|file|if_os)[ \t]+(\S+)[ \t]+([0-9]+)[ \t]*", line)
        if not match:
            raise ValueError(f"{source}:{number}: malformed entry {line!r}")
        kind, key, value = match.groups()
        if (kind, key) in entries:
            raise ValueError(f"{source}:{number}: duplicate {kind} {key}")
        entries[kind, key] = int(value)
    if not entries:
        raise ValueError(f"{source}: empty baseline")
    return entries


def check_deletion(kind, key, root):
    if kind == "metric":
        raise ValueError(f"cannot delete metric {key}")
    path = root / key
    try:
        path.lstat()
    except FileNotFoundError:
        return
    if kind == "file":
        count = path.read_bytes().count(b"\n")
        if count > FILE_CAP:
            raise ValueError(f"cannot delete file {key}: {count} lines exceeds {FILE_CAP}")
    else:
        # The guard groups by immediate parent, never by subtree.
        for swift in path.iterdir():
            if swift.suffix == ".swift" and swift.is_file() and not swift.is_symlink():
                with swift.open("rb") as lines:
                    if any(IF_OS.match(line) for line in lines):
                        raise ValueError(f"cannot delete if_os {key}: directive in {swift}")


def read_lf_text(path, source):
    mode = path.lstat().st_mode
    if stat.S_ISLNK(mode) or not stat.S_ISREG(mode):
        raise ValueError(f"{source}: baseline must be a regular file, not a symlink: {path}")
    raw = path.read_bytes()
    if b"\r" in raw:
        raise ValueError(f"{source}: carriage return is forbidden; use LF line endings")
    return raw.decode("utf-8")


def verify(base_path, head_path, root, current_path=None):
    base = parse(read_lf_text(base_path, "base"), "base")
    head = parse(read_lf_text(head_path, "head"), "head")
    for entry, limit in base.items():
        if entry not in head:
            check_deletion(*entry, root)
        elif head[entry] > limit:
            raise ValueError(f"{' '.join(entry)} increased from {limit} to {head[entry]}")

    additions = head.keys() - base.keys()
    for kind, key in additions:
        if kind != "metric":
            raise ValueError(f"new {kind} {key} is forbidden")
    if additions:
        # Only new metrics depend on HEAD's measurement. Never delegate old limits.
        output = (current_path.read_text(encoding="utf-8") if current_path else
                  subprocess.check_output(["bash", "ci/check_architecture_guards.sh", "--print"],
                                          cwd=root, text=True))
        current = parse(output, "--print")
        for entry in additions:
            if current.get(entry) != head[entry]:
                raise ValueError(f"new metric {entry[1]} must match --print exactly "
                                 f"(got {head[entry]}, measured {current.get(entry)})")


class BaselineTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.base = self.root / "base"
        self.head = self.root / "head"
        self.current = self.root / "current"
        self.current.write_text("metric new 3\n")

    def check(self, before, after, error=None):
        if before is not None:
            self.base.write_text("metric fixed 0\n" + before)
        self.head.write_text("metric fixed 0\n" + after)
        if error:
            with self.assertRaisesRegex((ValueError, OSError), error):
                verify(self.base, self.head, self.root, self.current)
        else:
            verify(self.base, self.head, self.root, self.current)

    def test_symlink_head(self):
        self.base.write_text("metric fixed 0\n")
        self.head.symlink_to(self.base)
        with self.assertRaisesRegex(ValueError, "head: .*symlink"):
            verify(self.base, self.head, self.root, self.current)

    def test_limits(self):
        for key in ("metric m", "file a", "if_os d"):
            with self.subTest(key=key):
                self.check(key + " 2", key + " 2")
                self.check(key + " 2", key + " 1")
                self.check(key + " 2", key + " 3", "increased")

    def test_parse(self):
        self.check(None, "", "base")
        for line in ("bad", "other k 1", "metric a -1", "file a 1 extra", "metric m 1.2",
                     "metric fixed 0"):
            error = "duplicate" if "fixed" in line else "malformed"
            self.check(line, "", error)
            self.check("", line, error)
        self.base.write_bytes(b"metric fixed 0\r\n")
        self.head.write_bytes(b"metric fixed 0\n")
        with self.assertRaisesRegex(ValueError, "carriage return"):
            verify(self.base, self.head, self.root, self.current)
        self.base.write_bytes(b"metric fixed 0\n")
        self.head.write_bytes(b"metric fixed 0\r\n")
        with self.assertRaisesRegex(ValueError, "carriage return"):
            verify(self.base, self.head, self.root, self.current)

    def test_add_remove(self):
        self.check("metric old 0", "", "cannot delete")
        self.check("metric old 3", "metric new 3", "cannot delete")
        self.check("", "file a 901", "new file")
        self.check("", "if_os d 1", "new if_os")
        self.check("", "metric new 3")
        self.check("", "metric fake 0", "must match")
        self.check("", "metric new 4", "must match")

    def test_file(self):
        before = "file a.swift 900"
        self.check(before, "")
        for count in (799, 800, 801):
            (self.root / "a.swift").write_text("\n" * count)
            self.check(before, "", "801 lines" if count > 800 else None)

    def test_directory(self):
        before = "if_os d 1"
        self.check(before, "")
        directory = self.root / "d"
        (directory / "child").mkdir(parents=True)
        (directory / "child/a.swift").write_text("#if os(iOS)")
        source = directory / "a.swift"
        source.write_text("// #if os(iOS)\n#if myos(iOS)")
        self.check(before, "")
        for directive in ("#if os(iOS)", "  #elseif DEBUG && !os(macOS)"):
            source.write_text(directive)
            self.check(before, "", "directive")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--base", type=Path)
    parser.add_argument("--head", type=Path, default=Path("ci/architecture-baseline.txt"))
    parser.add_argument("--current", type=Path, help="saved architecture guard --print output")
    args = parser.parse_args()
    if args.self_test:
        unittest.main(argv=[sys.argv[0]])
    if not args.base:
        parser.error("--base is required")
    try:
        verify(args.base, args.head, Path.cwd(), args.current)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        sys.exit(f"Architecture baseline error: {exc}")
    print("Architecture baseline monotonicity passed.")
