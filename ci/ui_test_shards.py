#!/usr/bin/env python3
"""Split an iOS UI test plan across several simulators of the same destination.

Xcode's own parallel testing clones the destination at test time: every clone is a new simulator
with a new UDID that boots stock (all daemons, ~250 processes, several GB) even when the destination
was slimmed, and the runtime log and crash audits never see them. CI instead creates N slim
simulators up front (booting while the app builds) and runs one `xcodebuild test-without-building`
per simulator on a share of the plan.

`plan` prints one line per shard, the extra xcodebuild arguments for it:
  - every shard but one runs `-only-testing:` the test methods it was given;
  - the remaining shard runs the plan itself minus everything given to the others
    (`-skip-testing:`). It also runs the unit-test target and anything this script did not see, so
    a test the static scan misses still runs exactly once.
`-only-testing` replaces a test plan's own selection rather than narrowing it (Xcode 27), so the
methods handed out come from the plan: its `selectedTests` when it has them, otherwise every
`func test...()` of the UI test sources minus the plan's `skippedTests`.

Shards are balanced by longest-processing-time-first on per-test durations this Mac measured
before (`record`, a JSON cache outside the repository); unknown tests count DEFAULT_SECONDS.

  ui_test_shards.py plan --plan P.xctestplan --target HappyClawUITests --sources Apps/iOS/UITests \
      --shards 2 [--durations cache.json --family iphone]
  xcrun xcresulttool get test-results tests --path R.xcresult --compact \
      | ui_test_shards.py record --durations cache.json --family iphone --target HappyClawUITests
  xcrun xcresulttool get test-results tests --path R.xcresult --compact | ui_test_shards.py flaky
      prints one GitHub warning per test that failed and then passed on a retry
      (`-retry-tests-on-failure`): it does not fail the run, but it is named
  ui_test_shards.py --self-test
"""

import argparse
import json
import os
import re
import sys
import tempfile

DEFAULT_SECONDS = 60.0
# Attributes and modifiers before a declaration: @MainActor, @available(...), final, public, ...
_PREFIX = r"^\s*(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s+|(?:final|public|internal|open|private|fileprivate|nonisolated)\s+)*"
CLASS_RE = re.compile(_PREFIX + r"class\s+([A-Za-z0-9_]+)\s*:\s*XCTestCase\b")
# Any other top-level-looking type or extension ends the current XCTestCase class: its test methods
# are not handed out and run in the catch-all shard instead of under a wrong class name.
OTHER_TYPE_RE = re.compile(_PREFIX + r"(?:class|struct|enum|actor|extension|protocol)\s+[A-Za-z0-9_]+")
METHOD_RE = re.compile(_PREFIX + r"func\s+(test[A-Za-z0-9_]*)\s*\(\s*\)")
IDENT_RE = re.compile(r"^[A-Za-z0-9_]+(/[A-Za-z0-9_]+)?$")


def strip_parens(name):
    return name[:-2] if name.endswith("()") else name


def plan_target(plan_path, target):
    with open(plan_path, encoding="utf-8") as f:
        plan = json.load(f)
    for entry in plan.get("testTargets", []):
        if entry.get("target", {}).get("name") == target:
            return entry
    return None


def scan_sources(sources):
    """Class/method identifiers of every XCTestCase test method under `sources`."""
    found = []
    for root, _, files in os.walk(sources):
        for name in sorted(files):
            if not name.endswith(".swift"):
                continue
            cls = None
            with open(os.path.join(root, name), encoding="utf-8") as f:
                for line in f:
                    m = CLASS_RE.match(line)
                    if m:
                        cls = m.group(1)
                        continue
                    if OTHER_TYPE_RE.match(line):
                        cls = None
                        continue
                    m = METHOD_RE.match(line)
                    if m and cls:
                        found.append(f"{cls}/{m.group(1)}")
    return sorted(set(found))


def plan_units(entry, sources):
    """Test methods (Class/method) the plan runs in this target."""
    if entry is None or entry.get("enabled") is False:
        return []
    selected = entry.get("selectedTests")
    if selected:
        units = [strip_parens(t) for t in selected]
    else:
        skipped = [strip_parens(t) for t in entry.get("skippedTests", [])]
        units = [u for u in scan_sources(sources)
                 if u not in skipped and u.split("/")[0] not in skipped]
    return sorted({u for u in units if IDENT_RE.match(u) and "/" in u})


def load_durations(path, family):
    if not path or not os.path.exists(path):
        return {}
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        table = data.get(family, {})
        return {k: float(v) for k, v in table.items() if isinstance(v, (int, float))}
    except (OSError, ValueError, AttributeError):
        return {}


def split(units, shards, durations):
    """[(load, [units])] for `shards` bins, longest first onto the least-loaded bin."""
    bins = [[0.0, []] for _ in range(shards)]
    for unit in sorted(units, key=lambda u: (-durations.get(u, DEFAULT_SECONDS), u)):
        target = min(bins, key=lambda b: b[0])
        target[0] += durations.get(unit, DEFAULT_SECONDS)
        target[1].append(unit)
    return bins


def plan_args(entry, target, sources, shards, durations):
    """Lists of xcodebuild arguments, one per shard that has work."""
    units = plan_units(entry, sources)
    if shards <= 1 or len(units) <= 1:
        return [[]]
    bins = split(units, min(shards, len(units)), durations)
    # The least-loaded bin runs the plan minus the others: it also carries the unit-test target and
    # anything the scan missed.
    rest = min(range(len(bins)), key=lambda i: bins[i][0])
    out = []
    for i, (_, mine) in enumerate(bins):
        if i == rest:
            others = [u for j, b in enumerate(bins) if j != i for u in b[1]]
            out.append([f"-skip-testing:{target}/{u}" for u in sorted(others)])
        elif mine:
            out.append([f"-only-testing:{target}/{u}" for u in sorted(mine)])
    # The catch-all shard first, so callers can treat shard 1 as "the plan".
    out.sort(key=lambda a: 0 if a and a[0].startswith("-skip-testing:") else 1)
    return out


def record(results, path, family, target, alpha=0.5):
    """Folds per-test durations of one result bundle into the cache (moving average)."""
    measured = {}

    def walk(node, bundle):
        kind = node.get("nodeType")
        if kind in ("UI test bundle", "Unit test bundle"):
            bundle = node.get("name")
        if kind == "Test Case" and bundle == target:
            ident = strip_parens(node.get("nodeIdentifier", ""))
            secs = node.get("durationInSeconds")
            if IDENT_RE.match(ident) and isinstance(secs, (int, float)) and node.get("result") in ("Passed", "Expected Failure"):
                measured[ident] = max(measured.get(ident, 0.0), float(secs))
        for child in node.get("children", []):
            walk(child, bundle)

    for node in results.get("testNodes", []):
        walk(node, None)
    if not measured:
        return 0
    data = {}
    if os.path.exists(path):
        try:
            with open(path, encoding="utf-8") as f:
                data = json.load(f)
            if not isinstance(data, dict):
                data = {}
        except (OSError, ValueError):
            data = {}
    table = data.get(family) if isinstance(data.get(family), dict) else {}
    for ident, secs in measured.items():
        old = table.get(ident)
        table[ident] = round(secs if not isinstance(old, (int, float)) else alpha * secs + (1 - alpha) * old, 1)
    data[family] = dict(sorted(table.items()))
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".ui-test-durations.", dir=os.path.dirname(os.path.abspath(path)))
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=1, sort_keys=True)
    os.replace(tmp, path)
    return len(measured)


def flaky_tests(results):
    """Identifiers of test cases that passed only after a failed repetition."""
    found = []

    def walk(node):
        if node.get("nodeType") == "Test Case":
            reps = [c for c in node.get("children", []) if c.get("nodeType") == "Repetition"]
            if node.get("result") == "Passed" and any(r.get("result") == "Failed" for r in reps):
                found.append((strip_parens(node.get("nodeIdentifier", node.get("name", "?"))), len(reps)))
            return
        for child in node.get("children", []):
            walk(child)

    for node in results.get("testNodes", []):
        walk(node)
    return found


def self_test():
    failures = 0

    def check(name, ok):
        nonlocal failures
        print(("ok   " if ok else "FAIL ") + name)
        failures += 0 if ok else 1

    with tempfile.TemporaryDirectory() as tmp:
        src = os.path.join(tmp, "UITests")
        os.makedirs(src)
        with open(os.path.join(src, "A.swift"), "w") as f:
            f.write("final class AUITests: XCTestCase {\n    func testOne() throws {}\n    @MainActor func testTwo() {}\n    func helper() {}\n}\n")
        with open(os.path.join(src, "B.swift"), "w") as f:
            f.write("class BUITests: XCTestCase {\n    func testThree() async throws {}\n}\n")
        with open(os.path.join(src, "C.swift"), "w") as f:
            f.write("final class CUITests: XCTestCase {\n    func testFour() {}\n    func testFive() {}\n}\n")
        with open(os.path.join(src, "D.swift"), "w") as f:
            f.write("class BaseCase: XCTestCase {\n    func testBase() {}\n}\n"
                    "@MainActor final class EUITests: XCTestCase {\n    @MainActor func testSix() {}\n}\n"
                    "final class FUITests: BaseCase {\n    func testSeven() {}\n}\n"
                    "private struct Helper {\n    func testNotATest() {}\n}\n")
        T = "UITarget"
        full = {"target": {"name": T}}
        smoke = {"target": {"name": T}, "selectedTests": ["AUITests/testOne()", "CUITests/testFour()", "CUITests/testFive()"]}
        skipped = {"target": {"name": T}, "skippedTests": ["BUITests", "CUITests/testFive()"]}

        check("the source scan finds XCTestCase test methods, also behind attributes, and never "
              "files a method under the wrong class",
              scan_sources(src) == ["AUITests/testOne", "AUITests/testTwo", "BUITests/testThree", "BaseCase/testBase",
                                    "CUITests/testFive", "CUITests/testFour", "EUITests/testSix"])
        check("a plan with selectedTests hands out exactly those", plan_units(smoke, src) == ["AUITests/testOne", "CUITests/testFive", "CUITests/testFour"])
        check("skippedTests remove classes and methods",
              plan_units(skipped, src) == ["AUITests/testOne", "AUITests/testTwo", "BaseCase/testBase", "CUITests/testFour", "EUITests/testSix"])
        check("a disabled target has no units", plan_units({"target": {"name": T}, "enabled": False}, src) == [])
        check("one shard runs the plan unchanged", plan_args(full, T, src, 1, {}) == [[]])

        dur = {"AUITests/testOne": 75, "CUITests/testFour": 68, "CUITests/testFive": 55}
        shards = plan_args(smoke, T, src, 2, dur)
        flat = [a for s in shards for a in s]
        only = sorted(a.split(":", 1)[1] for a in flat if a.startswith("-only-testing:"))
        skip = sorted(a.split(":", 1)[1] for a in flat if a.startswith("-skip-testing:"))
        check("two shards: the catch-all comes first and skips exactly what the other runs",
              len(shards) == 2 and shards[0][0].startswith("-skip-testing:") and only == skip)
        check("longest first: 68 + 55 share a shard, 75 stays in the lighter catch-all",
              only == [f"{T}/CUITests/testFive", f"{T}/CUITests/testFour"])
        check("more shards than tests are capped", len(plan_args(smoke, T, src, 8, dur)) == 3)
        three = plan_args(full, T, src, 3, {})
        covered = sorted(a.split(":", 1)[1] for s in three[1:] for a in s)
        check("full plan, three shards: every method handed out is skipped by the catch-all",
              covered == sorted(a.split(":", 1)[1] for a in three[0]))

        cache = os.path.join(tmp, "cache", "d.json")
        results = {"testNodes": [{"nodeType": "Test Plan", "children": [
            {"nodeType": "Unit test bundle", "name": "Unit", "children": [
                {"nodeType": "Test Case", "nodeIdentifier": "U/testX()", "durationInSeconds": 1, "result": "Passed"}]},
            {"nodeType": "UI test bundle", "name": T, "children": [{"nodeType": "Test Suite", "children": [
                {"nodeType": "Test Case", "nodeIdentifier": "AUITests/testOne()", "durationInSeconds": 40, "result": "Passed"},
                {"nodeType": "Test Case", "nodeIdentifier": "AUITests/testTwo()", "durationInSeconds": 9, "result": "Failed"}]}]}]}]}
        n1 = record(results, cache, "iphone", T)
        first = load_durations(cache, "iphone")
        results["testNodes"][0]["children"][1]["children"][0]["children"][0]["durationInSeconds"] = 80
        record(results, cache, "iphone", T)
        check("record keeps passed tests of the UI target only", n1 == 1 and first == {"AUITests/testOne": 40.0})
        check("record averages with earlier runs and keeps families apart",
              load_durations(cache, "iphone") == {"AUITests/testOne": 60.0} and load_durations(cache, "ipad") == {})
        retried = {"testNodes": [{"nodeType": "Test Plan", "children": [{"nodeType": "UI test bundle", "name": T, "children": [
            {"nodeType": "Test Case", "nodeIdentifier": "AUITests/testOne()", "result": "Passed", "children": [
                {"nodeType": "Repetition", "name": "First Run", "result": "Failed"},
                {"nodeType": "Repetition", "name": "Retry 1", "result": "Passed"}]},
            {"nodeType": "Test Case", "nodeIdentifier": "AUITests/testTwo()", "result": "Failed", "children": [
                {"nodeType": "Repetition", "result": "Failed"}, {"nodeType": "Repetition", "result": "Failed"}]},
            {"nodeType": "Test Case", "nodeIdentifier": "AUITests/testThree()", "result": "Passed"}]}]}]}
        check("a test that passed only on a retry is flaky; failed and clean ones are not",
              flaky_tests(retried) == [("AUITests/testOne", 2)])
        with open(cache, "w") as f:
            f.write("not json")
        check("a corrupt cache is ignored", load_durations(cache, "iphone") == {} and record(results, cache, "iphone", T) == 1)

    print("ui_test_shards.py self-test " + ("passed" if failures == 0 else f"failed ({failures})"))
    return 1 if failures else 0


def main():
    if sys.argv[1:] == ["--self-test"]:
        return self_test()
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    p = sub.add_parser("plan")
    p.add_argument("--plan", required=True)
    p.add_argument("--target", required=True)
    p.add_argument("--sources", required=True)
    p.add_argument("--shards", type=int, required=True)
    p.add_argument("--durations")
    p.add_argument("--family", default="iphone")
    sub.add_parser("flaky")
    r = sub.add_parser("record")
    r.add_argument("--durations", required=True)
    r.add_argument("--family", default="iphone")
    r.add_argument("--target", required=True)
    args = parser.parse_args()
    if args.cmd == "plan":
        entry = plan_target(args.plan, args.target)
        for shard in plan_args(entry, args.target, args.sources, args.shards, load_durations(args.durations, args.family)):
            print(" ".join(shard))
        return 0
    try:
        results = json.load(sys.stdin)
    except ValueError:
        return 0
    if args.cmd == "flaky":
        for ident, reps in flaky_tests(results):
            print(f"::warning title=Flaky UI test::{ident} failed, then passed on retry ({reps} runs)")
        return 0
    n = record(results, args.durations, args.family, args.target)
    print(f"Recorded {n} UI test duration(s) for {args.family}.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
