#!/usr/bin/env python3
"""Local CI evidence: a PR whose description carries a passing local `ci/run_all_tests.sh` record
for its exact diff skips the remote "SwiftPM Unit Tests" job (same tests, same self-hosted Mac).

The record is an HTML comment printed by `ci/run_all_tests.sh` after every guard, self-test and
SwiftPM suite passed on a clean working tree:

    <!-- local-ci {"fingerprint":"<sha256>","head":"<sha>"} -->

`fingerprint` is the same diff fingerprint `opus_review_gate.py` uses (`git diff --binary` of
<base>...<head>, git config pinned), so any later code change invalidates it while a rebase that
keeps the diff keeps it valid. Like the Opus record it is self-attested: it proves the record
matches the diff, not that the run happened. Releases always run the full suites regardless.

Usage:
  local_ci_gate.py stamp [--base origin/main] [--head HEAD]
  local_ci_gate.py verify --body-file F --base SHA --head SHA   (exit 0 = valid record)
  local_ci_gate.py --self-test
"""
from __future__ import annotations

import argparse, json, os, re, subprocess, sys

# Importing the sibling must not leave ci/__pycache__ behind: that would make the tree dirty.
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from opus_review_gate import fingerprint  # noqa: E402

RECORD_RE = re.compile(r"<!--\s*local-ci\s+(\{.*?\})\s*-->", re.S)
SHA_RE = re.compile(r"[0-9a-f]{40}")


def check(body: str, expected_fp: str) -> list[str]:
    matches = RECORD_RE.findall(body or "")
    if not matches:
        return ["PR 描述里没有 `<!-- local-ci {...} -->` 记录"]
    try:
        rec = json.loads(matches[-1])
    except ValueError as e:
        return [f"local-ci 记录不是合法 JSON：{e}"]
    if not isinstance(rec, dict):
        return ["local-ci 记录必须是 JSON 对象"]
    if not (isinstance(rec.get("head"), str) and SHA_RE.fullmatch(rec["head"])):
        return ["local-ci 记录的 head 必须是 40 位提交 SHA"]
    if rec.get("fingerprint") != expected_fp:
        return ["指纹与当前 diff 不符：本机全量测试后代码又改过，重跑 ci/run_all_tests.sh 并更新记录"]
    return []


def dirty(cwd: str | None = None) -> bool:
    out = subprocess.run(["git", "status", "--porcelain", "--untracked-files=normal"],
                         check=True, capture_output=True, text=True, cwd=cwd).stdout
    return bool(out.strip())


def self_test() -> None:
    fp = "a" * 64
    sha = "1" * 40
    ok = f'x <!-- local-ci {{"fingerprint":"{fp}","head":"{sha}"}} -->'
    assert check(ok, fp) == []
    assert check("", fp)
    assert check(ok, "b" * 64)
    assert check("<!-- local-ci {bad} -->", fp)
    assert check("<!-- local-ci [1] -->", fp)
    stale = ok.replace(fp, "c" * 64)
    assert check(stale + "\n" + ok, fp) == [] and check(ok + "\n" + stale, fp)
    assert check(ok.replace(sha, "abc"), fp)
    assert check(ok.replace(f',"head":"{sha}"', ""), fp)
    _self_test_dirty()
    print("local_ci_gate self-test passed")


def _self_test_dirty() -> None:
    import tempfile
    with tempfile.TemporaryDirectory() as d:
        env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        def git(*args):
            subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *args],
                           cwd=d, check=True, capture_output=True, env=env)
        git("init", "-q")
        with open(os.path.join(d, "a.txt"), "w") as f:
            f.write("a\n")
        assert dirty(d), "an untracked file is dirty"
        git("add", "-A"); git("commit", "-qm", "a")
        assert not dirty(d), "a committed tree is clean"
        with open(os.path.join(d, "a.txt"), "w") as f:
            f.write("b\n")
        assert dirty(d), "an edited file is dirty"


def main() -> int:
    if sys.argv[1:] == ["--self-test"]:
        self_test(); return 0
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    for name in ("stamp", "verify"):
        s = sub.add_parser(name)
        s.add_argument("--base", default="origin/main")
        s.add_argument("--head", default="HEAD")
        if name == "verify":
            s.add_argument("--body-file", required=True)
    a = p.parse_args()
    fp = fingerprint(a.base, a.head)
    if a.cmd == "stamp":
        if dirty():
            print("工作区有未提交的改动：提交后重跑才能生成 local-ci 记录（记录要对应已提交的 diff）", file=sys.stderr)
            return 1
        head = subprocess.run(["git", "rev-parse", a.head], check=True, capture_output=True, text=True).stdout.strip()
        print(f'<!-- local-ci {json.dumps({"fingerprint": fp, "head": head}, separators=(",", ":"))} -->')
        return 0
    with open(a.body_file, encoding="utf-8") as f:
        errs = check(f.read(), fp)
    for e in errs:
        print(e)
    return 1 if errs else 0


if __name__ == "__main__":
    sys.exit(main())
