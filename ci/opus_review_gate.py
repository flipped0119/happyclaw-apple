#!/usr/bin/env python3
"""Review gate: validates an optional local Opus / Gemini / Codex review record bound to the PR diff.

The review record lives in the PR body as an HTML comment:

    <!-- opus-review {"model":"claude-opus-5-5","fingerprint":"<sha256>","score":93,"blockers":0} -->

`fingerprint` is the sha256 of the raw bytes of `git diff --binary --full-index <base>...<head>`
(whitespace and binary changes included; git config is ignored and diff options pinned, though a
very different git version could still format a diff differently), so it binds
the review to the reviewed changes: any later code change invalidates it, while rebasing onto a newer
main without touching the diff keeps it valid.

Compatibility mode (default for `verify`):
  When no `<!-- opus-review ... -->` record is present in the PR body, `verify` passes with a notice
  so external automated review gates (e.g. `mr-gate` / `codex-review`) are not deadlocked by a missing
  legacy local stamp. Whenever an explicit `<!-- opus-review ... -->` record IS present (or when
  `--require-stamp` is passed), full validation is enforced: an Opus, Gemini, or Codex model
  (`claude-opus-*`, `gemini-*`, `gpt-*`, or `codex-*`), score >= 90, zero blockers, and exact diff
  fingerprint match.

Usage:
  opus_review_gate.py fingerprint [--base origin/main] [--head HEAD]
  opus_review_gate.py stamp --model M --score N --blockers N [--base ..] [--head ..]
  opus_review_gate.py verify --body-file F --base SHA --head SHA [--require-stamp]
  opus_review_gate.py --self-test
"""
from __future__ import annotations

import argparse, hashlib, json, os, re, subprocess, sys, tempfile

MIN_SCORE = 90
RECORD_RE = re.compile(r"<!--\s*opus-review\s+(\{.*?\})\s*-->", re.S)
MARKER_RE = re.compile(r"<!--\s*opus-review\b(.*?)-->", re.S)


MODEL_RE = re.compile(
    r"(?:claude-opus|gemini|codex|gpt)-[A-Za-z0-9._-]+(?:\[[A-Za-z0-9]+\])?"
)


def fingerprint(base: str, head: str, cwd: str | None = None) -> str:
    # Pin every knob that user/system git config could change, so a local stamp and CI agree.
    env = {k: v for k, v in os.environ.items()
           if k not in ("GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT") and not k.startswith("GIT_CONFIG_KEY_")
           and not k.startswith("GIT_CONFIG_VALUE_")}
    env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
    diff = subprocess.run(["git", "-c", "core.quotePath=true", "-c", f"diff.orderFile={os.devnull}",
                           "-c", "diff.suppressBlankEmpty=false", "diff", "--no-color", "--no-ext-diff",
                           "--no-textconv", "--no-renames", "--binary", "--full-index",
                           "--diff-algorithm=myers", "--no-indent-heuristic", "--src-prefix=a/",
                           "--dst-prefix=b/", "-U3", "--no-relative", f"{base}...{head}"],
                          check=True, capture_output=True, cwd=cwd, env=env).stdout
    return hashlib.sha256(diff).hexdigest()


def _reject_constant(name):
    raise ValueError(f"非法数值 {name}")


def has_record(body: str) -> bool:
    return bool(MARKER_RE.search(body or ""))


def check(body: str, expected_fp: str, *, require_stamp: bool = False) -> list[str]:
    markers = MARKER_RE.findall(body or "")
    if not markers:
        if not require_stamp:
            return []
        return ["PR 描述里没有 `<!-- opus-review {...} -->` 记录；本地跑 Opus / Gemini / Codex 独立评审后用 "
                "`python3 ci/opus_review_gate.py stamp ...` 生成并贴进 PR 描述"]
    payload = markers[-1].strip()
    try:
        rec = json.loads(payload, parse_constant=_reject_constant)
    except ValueError as e:
        return [f"opus-review 记录不是合法 JSON：{e}"]
    errs = []
    if not isinstance(rec, dict):
        return ["opus-review 记录必须是 JSON 对象"]
    if not (isinstance(rec.get("model"), str) and MODEL_RE.fullmatch(rec["model"])):
        errs.append(f"评审模型必须是 Opus / Gemini / Codex（claude-opus-* / gemini-* / gpt-* / codex-*），记录里是 {rec.get('model')!r}")
    score = rec.get("score")
    if type(score) is not int or not MIN_SCORE <= score <= 100:
        errs.append(f"评分须 >= {MIN_SCORE}，记录里是 {score!r}")
    if type(rec.get("blockers")) is not int or rec.get("blockers") != 0:
        errs.append(f"卡点（blockers）须为 0，记录里是 {rec.get('blockers')!r}")
    if rec.get("fingerprint") != expected_fp:
        errs.append("指纹与当前 diff 不符：评审后代码又改过，重新评审并更新记录"
                    f"（期望 {expected_fp[:12]}…，记录 {str(rec.get('fingerprint'))[:12]}…）")
    return errs


def self_test() -> None:
    fp = "a" * 64
    ok = f'x <!-- opus-review {{"model":"claude-opus-5-5","fingerprint":"{fp}","score":92,"blockers":0}} -->'
    assert check(ok, fp) == []
    assert check("", fp) == []
    assert check("PR body without legacy stamp", fp) == []
    assert not has_record("") and not has_record("PR body without legacy stamp")
    assert has_record(ok)
    assert check("", fp, require_stamp=True)
    assert check(ok.replace("92", "89"), fp)
    assert check(ok.replace('"blockers":0', '"blockers":1'), fp)
    assert check(ok.replace("92", "101"), fp)
    assert check(ok.replace("92", "92.5"), fp)
    assert check(ok.replace("92", "NaN"), fp)
    assert check(ok.replace('"blockers":0', '"blockers":false'), fp)
    assert check(ok.replace('"blockers":0', '"blockers":0.0'), fp)
    assert check(ok.replace("claude-opus-5-5", "claude-opus-5-6"), fp) == []
    assert check(ok.replace("claude-opus-5-5", "gemini-4-neon-high"), fp) == []
    assert check(ok.replace("claude-opus-5-5", "gemini-4-neon-high[1m]"), fp) == []
    assert check(ok.replace("claude-opus-5-5", "gpt-6.3-astra"), fp) == []
    assert check(ok.replace("claude-opus-5-5", "codex-mini"), fp) == []
    assert check(ok.replace("claude-opus-5-5", "claude-sonnet-5-5"), fp)
    assert check(ok.replace("claude-opus-5-5", "not-claude-opus-5-5"), fp)
    assert check(ok.replace("claude-opus-5-5", "not-gemini-4"), fp)
    assert check(ok.replace("claude-opus-5-5", "not-gpt-6.3"), fp)
    assert check(ok.replace("claude-opus-5-5", "gemini-4[]"), fp)
    assert check(ok, "b" * 64)
    assert check("<!-- opus-review {bad} -->", fp)
    assert check("<!-- opus-review [1] -->", fp)
    assert check("<!-- opus-review -->", fp)
    stale = ok.replace("92", "50")
    assert check(stale + "\n" + ok, fp) == [] and check(ok + "\n" + stale, fp)
    _self_test_fingerprint()
    print("opus_review_gate self-test passed")


def _self_test_fingerprint() -> None:
    with tempfile.TemporaryDirectory() as d:
        env = {**os.environ, "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1"}
        def git(*args):
            subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@t", *args],
                           cwd=d, check=True, capture_output=True, env=env)
        def commit(name, data):
            with open(os.path.join(d, name), "wb") as f:
                f.write(data)
            git("add", "-A"); git("commit", "-qm", name)
        git("init", "-q", "-b", "main"); commit("a.txt", b"a\n"); git("branch", "base")
        seen = set()
        for name, data in [("a.txt", b"b\n"), ("a.txt", b"b  \n"), ("a.txt", b"  b\n"),
                           ("x.bin", b"\x00\x01"), ("x.bin", b"\x00\x02")]:
            commit(name, data)
            fp = fingerprint("base", "HEAD", cwd=d)
            assert fp not in seen, f"fingerprint unchanged after editing {name}"
            seen.add(fp)
        git("config", "diff.noprefix", "true"); git("config", "diff.algorithm", "histogram")
        git("config", "diff.context", "7"); git("config", "diff.suppressBlankEmpty", "true")
        assert fingerprint("base", "HEAD", cwd=d) == fp, "repo git config changed the fingerprint"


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
            s.add_argument("--require-stamp", action="store_true")
    a = p.parse_args()
    fp = fingerprint(a.base, a.head)
    if a.cmd == "fingerprint":
        print(fp); return 0
    if a.cmd == "stamp":
        rec = {"model": a.model, "fingerprint": fp, "score": a.score, "blockers": a.blockers}
        line = f"<!-- opus-review {json.dumps(rec, separators=(',', ':'))} -->"
        errs = check(line, fp, require_stamp=True)
        print(line)
        for e in errs:
            print(f"warning: {e}", file=sys.stderr)
        return 0
    with open(a.body_file, encoding="utf-8") as f:
        body = f.read()
    errs = check(body, fp, require_stamp=a.require_stamp)
    for e in errs:
        print(f"::error::{e}")
    if not errs:
        if has_record(body):
            print(f"Opus review gate passed (verified local stamp, fingerprint {fp[:12]}…)")
        else:
            print("::notice::No legacy opus-review stamp in PR body; delegating independent review to external mr-gate (codex-review).")
            print(f"Opus review gate passed (mr-gate compatibility mode, fingerprint {fp[:12]}…)")
    return 1 if errs else 0


if __name__ == "__main__":
    sys.exit(main())
