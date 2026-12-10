#!/usr/bin/env python3
"""Opus review gate: a PR must carry a local Opus sub-agent review bound to its exact diff.

The review record lives in the PR body as an HTML comment:

    <!-- opus-review {"model":"claude-opus-5-5","fingerprint":"<sha256>","score":93,"blockers":0} -->

`fingerprint` is the sha256 of `git patch-id --stable` over `git diff <base>...<head>`, so it binds
the review to the reviewed changes: any later code change invalidates it, while rebasing onto a newer
main without touching the diff keeps it valid. The gate requires an Opus model, score >= 90 and zero
blockers. It calls no model, costs no quota, and is self-attested (it proves the record matches the
diff, not that a model produced it).

Usage:
  opus_review_gate.py fingerprint [--base origin/main] [--head HEAD]
  opus_review_gate.py stamp --model M --score N --blockers N [--base ..] [--head ..]
  opus_review_gate.py verify --body-file F --base SHA --head SHA
  opus_review_gate.py --self-test
"""
import argparse, hashlib, json, re, subprocess, sys

MIN_SCORE = 90
RECORD_RE = re.compile(r"<!--\s*opus-review\s+(\{.*?\})\s*-->", re.S)


def fingerprint(base: str, head: str) -> str:
    diff = subprocess.run(["git", "diff", "--no-color", "--no-ext-diff", f"{base}...{head}"],
                          check=True, capture_output=True).stdout
    pid = subprocess.run(["git", "patch-id", "--stable"], input=diff, check=True,
                         capture_output=True).stdout.split()
    return hashlib.sha256(pid[0] if pid else b"empty").hexdigest()


def check(body: str, expected_fp: str) -> list[str]:
    matches = RECORD_RE.findall(body or "")
    if not matches:
        return ["PR 描述里没有 `<!-- opus-review {...} -->` 记录；本地跑 Opus 子代理评审后用 "
                "`python3 ci/opus_review_gate.py stamp ...` 生成并贴进 PR 描述"]
    try:
        rec = json.loads(matches[-1])
    except json.JSONDecodeError as e:
        return [f"opus-review 记录不是合法 JSON：{e}"]
    errs = []
    if not re.search(r"opus", str(rec.get("model", "")), re.I):
        errs.append(f"评审模型必须是 Opus，记录里是 {rec.get('model')!r}")
    score = rec.get("score")
    if not isinstance(score, (int, float)) or score < MIN_SCORE:
        errs.append(f"评分须 >= {MIN_SCORE}，记录里是 {score!r}")
    if rec.get("blockers") != 0:
        errs.append(f"卡点（blockers）须为 0，记录里是 {rec.get('blockers')!r}")
    if rec.get("fingerprint") != expected_fp:
        errs.append("指纹与当前 diff 不符：评审后代码又改过，重新评审并更新记录"
                    f"（期望 {expected_fp[:12]}…，记录 {str(rec.get('fingerprint'))[:12]}…）")
    return errs


def self_test() -> None:
    fp = "a" * 64
    ok = f'x <!-- opus-review {{"model":"claude-opus-5-5","fingerprint":"{fp}","score":92,"blockers":0}} -->'
    assert check(ok, fp) == []
    assert check("", fp)
    assert check(ok.replace("92", "89"), fp)
    assert check(ok.replace('"blockers":0', '"blockers":1'), fp)
    assert check(ok.replace("opus", "sonnet"), fp)
    assert check(ok, "b" * 64)
    assert check("<!-- opus-review {bad} -->", fp)
    print("opus_review_gate self-test passed")


def main() -> int:
    if sys.argv[1:] == ["--self-test"]:
        self_test(); return 0
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    for name in ("fingerprint", "stamp", "verify"):
        s = sub.add_parser(name)
        s.add_argument("--base", default="origin/main")
        s.add_argument("--head", default="HEAD")
        if name == "stamp":
            s.add_argument("--model", required=True)
            s.add_argument("--score", type=int, required=True)
            s.add_argument("--blockers", type=int, required=True)
        if name == "verify":
            s.add_argument("--body-file", required=True)
    a = p.parse_args()
    fp = fingerprint(a.base, a.head)
    if a.cmd == "fingerprint":
        print(fp); return 0
    if a.cmd == "stamp":
        rec = {"model": a.model, "fingerprint": fp, "score": a.score, "blockers": a.blockers}
        line = f"<!-- opus-review {json.dumps(rec, separators=(',', ':'))} -->"
        errs = check(line, fp)
        print(line)
        for e in errs:
            print(f"warning: {e}", file=sys.stderr)
        return 0
    with open(a.body_file, encoding="utf-8") as f:
        errs = check(f.read(), fp)
    for e in errs:
        print(f"::error::{e}")
    if not errs:
        print(f"Opus review gate passed (fingerprint {fp[:12]}…)")
    return 1 if errs else 0


if __name__ == "__main__":
    sys.exit(main())
