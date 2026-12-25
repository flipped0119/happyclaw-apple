#!/usr/bin/env python3
"""Give every tracked file a modification time derived from its content.

A fresh checkout stamps all files "now", so incremental builds that keep their products between jobs
(self-hosted runner) recompile everything although nothing changed. With a time that depends only on
the git blob, an unchanged file looks unchanged and an edited one looks edited: Swift sources are
compared with the time recorded by the last build for equality. C headers and module maps are compared
as "newer than the product" instead, so they keep their checkout time and always count as edited.

  ci/stable_mtimes.py [REPO]       restamp the files of HEAD that match it
  ci/stable_mtimes.py --self-test
"""

import os
import subprocess
import sys
import tempfile

BASE = 1_000_000_000  # 2001-09-09; the 28-bit offset below ends in March 2010
NEWER_THAN = (b".h", b".hpp", b".modulemap", b".pch")


def git(repo, *args):
    return subprocess.run(["git", "-C", repo, *args], check=True, capture_output=True).stdout


def stamp_of(blob):
    """Seconds and nanoseconds both come from the hash: 2^56 distinct times."""
    return (BASE + int(blob[:7], 16)) * 1_000_000_000 + int(blob[7:14], 16)


def restamp(repo):
    # Files that differ from HEAD keep their time: their content is not the blob's.
    dirty = set(git(repo, "diff", "--name-only", "--no-renames", "-z", "HEAD").split(b"\0"))
    count = 0
    for entry in git(repo, "ls-tree", "-r", "-z", "HEAD").split(b"\0"):
        if not entry:
            continue
        meta, path = entry.split(b"\t", 1)
        mode, kind, blob = meta.decode().split()
        if kind != "blob" or path in dirty or path.endswith(NEWER_THAN):
            continue
        ns = stamp_of(blob)
        full = os.path.join(os.fsencode(repo), path)
        os.utime(full, ns=(ns, ns), follow_symlinks=False)
        count += 1
    return count


def self_test():
    with tempfile.TemporaryDirectory() as tmp:
        env_git = ["-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "core.hooksPath=/dev/null"]
        a, b = os.path.join(tmp, "a"), os.path.join(tmp, "b")
        os.makedirs(a)
        git(a, "init", "-q")

        def write(repo, name, text):
            with open(os.path.join(repo, name), "w", encoding="utf-8") as f:
                f.write(text)

        def mtime(repo, name):
            return os.lstat(os.path.join(repo, name)).st_mtime_ns
        write(a, "one.swift", "1")
        write(a, "中 文.swift", "2")
        write(a, "c.h", "3")
        os.symlink("missing", os.path.join(a, "link"))
        git(a, "add", "-A")
        git(a, *env_git, "commit", "-qm", "x")
        subprocess.run(["git", "clone", "-q", a, b], check=True)
        assert restamp(a) == 3 and restamp(b) == 3
        for name in ("one.swift", "中 文.swift", "link"):
            assert mtime(a, name) == mtime(b, name), name
        before = mtime(a, "one.swift")
        write(a, "one.swift", "changed")
        dirty = mtime(a, "one.swift")
        restamp(a)
        assert mtime(a, "one.swift") == dirty, "an uncommitted edit keeps its time"
        git(a, *env_git, "commit", "-qam", "y")
        restamp(a)
        assert mtime(a, "one.swift") not in (before, dirty), "new content gets a new time"
        assert git(a, "status", "--porcelain") == b"", "restamping must not dirty the tree"
        assert mtime(a, "c.h") > (BASE + 2**28) * 1_000_000_000, "headers keep their checkout time"
        git(a, "mv", "one.swift", "moved.swift")
        assert restamp(a) == 2, "a staged rename is skipped"
    print("stable_mtimes.py self-test passed")


if __name__ == "__main__":
    if sys.argv[1:] == ["--self-test"]:
        self_test()
    else:
        print(f"Restamped {restamp(sys.argv[1] if len(sys.argv) > 1 else '.')} files from their content")
