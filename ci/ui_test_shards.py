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

Shards are balanced by longest-processing-time-first (LPT) greedy bin packing using:
  1. Per-test durations measured on this runner (`record`, a JSON cache outside the repository),
     including `Skipped` tests so opt-in and opposite-family `XCTSkip` tests do not carry phantom
     weights;
  2. Checked-in cold-start baseline weights (`ci/ui-test-durations-baseline.json`) when a test has
     no measured entry yet;
  3. `DEFAULT_SECONDS` for brand-new tests not in either table.

  ui_test_shards.py plan --plan P.xctestplan --target HappyClawUITests --sources Apps/iOS/UITests \
      --shards 2 [--durations cache.json --baseline baseline.json --family iphone]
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
SKIPPED_SECONDS = 0.5
DEFAULT_BASELINE_PATH = os.path.join(
    os.path.dirname(os.path.abspath(__file__)), "ui-test-durations-baseline.json"
)

# Attributes and modifiers before a declaration: @MainActor, @available(...), final, public, ...
_PREFIX = r"^\s*(?:@[A-Za-z_][A-Za-z0-9_]*(?:\([^)]*\))?\s+|(?:final|public|internal|open|private|fileprivate|nonisolated)\s+)*"
CLASS_RE = re.compile(_PREFIX + r"class\s+([A-Za-z0-9_]+)\s*:\s*XCTestCase\b")
EXTENSION_RE = re.compile(_PREFIX + r"extension\s+([A-Za-z0-9_]+)\b")
OTHER_TYPE_RE = re.compile(_PREFIX + r"(?:class|struct|enum|actor|extension|protocol)\s+[A-Za-z0-9_]+")
METHOD_RE = re.compile(_PREFIX + r"func\s+(test[A-Za-z0-9_]*)\s*\(\s*\)")
IDENT_RE = re.compile(r"^[A-Za-z0-9_]+(/[A-Za-z0-9_]+)?$")


def strip_parens(name):
    return name[:-2] if name.endswith("()") else name


def strip_comments_and_strings(text):
    """Blank out Swift comments and string contents while preserving newlines and code tokens.

    Brace characters inside line comments, nested block comments, single-line strings, or
    multiline string literals are replaced with spaces so brace-depth tracking stays accurate.
    Expressions inside `\\(...)` string interpolations remain balanced code.
    """
    out = []
    n = len(text)
    i = 0
    block_comment_depth = 0
    in_string = False
    multiline_string = False
    # Each entry is [open_paren_depth, enclosing_string_was_multiline].
    interp_stack = []

    while i < n:
        ch = text[i]
        nxt = text[i + 1] if i + 1 < n else ""

        if block_comment_depth > 0:
            if ch == "/" and nxt == "*":
                block_comment_depth += 1
                out.append("  ")
                i += 2
            elif ch == "*" and nxt == "/":
                block_comment_depth -= 1
                out.append("  ")
                i += 2
            else:
                out.append("\n" if ch == "\n" else " ")
                i += 1
            continue

        if in_string:
            if multiline_string and text[i:i + 3] == '"""':
                in_string = False
                multiline_string = False
                out.append("   ")
                i += 3
                continue
            if not multiline_string and ch == '"':
                in_string = False
                out.append(" ")
                i += 1
                continue
            if ch == "\\":
                if nxt == "(":
                    interp_stack.append([1, multiline_string])
                    in_string = False
                    multiline_string = False
                    out.append("  ")
                    i += 2
                    continue
                if i + 1 < n:
                    out.append(" ")
                    out.append("\n" if nxt == "\n" else " ")
                    i += 2
                    continue
            if not multiline_string and ch == "\n":
                in_string = False
                out.append("\n")
                i += 1
                continue
            out.append("\n" if ch == "\n" else " ")
            i += 1
            continue

        # Normal Swift code
        if ch == "/" and nxt == "/":
            out.append("  ")
            i += 2
            while i < n and text[i] != "\n":
                out.append(" ")
                i += 1
            continue
        if ch == "/" and nxt == "*":
            block_comment_depth = 1
            out.append("  ")
            i += 2
            continue
        if text[i:i + 3] == '"""':
            in_string = True
            multiline_string = True
            out.append("   ")
            i += 3
            continue
        if ch == '"':
            in_string = True
            multiline_string = False
            out.append(" ")
            i += 1
            continue
        if interp_stack:
            if ch == "(":
                interp_stack[-1][0] += 1
            elif ch == ")":
                interp_stack[-1][0] -= 1
                if interp_stack[-1][0] == 0:
                    _, was_multiline = interp_stack.pop()
                    in_string = True
                    multiline_string = was_multiline
                    out.append(" ")
                    i += 1
                    continue
        out.append(ch)
        i += 1

    return "".join(out)


def plan_target(plan_path, target):
    with open(plan_path, encoding="utf-8") as f:
        plan = json.load(f)
    for entry in plan.get("testTargets", []):
        if entry.get("target", {}).get("name") == target:
            return entry
    return None


def _collect_swift_files(sources):
    cleaned = []
    for root, _, files in os.walk(sources):
        for name in sorted(files):
            if not name.endswith(".swift"):
                continue
            with open(os.path.join(root, name), encoding="utf-8") as f:
                cleaned.append(strip_comments_and_strings(f.read()))
    return cleaned


def scan_sources(sources):
    """Class/method identifiers of every XCTestCase test method under `sources`.

    Tracks brace nesting depth so nested helper types (`enum`, `struct`, `class`, `actor`) inside
    an `XCTestCase` neither terminate the enclosing test class nor leak decoy `func test...()`
    declarations into the shard list.
    """
    cleaned_files = _collect_swift_files(sources)

    # Pass 1: discover top-level XCTestCase classes so extensions in any file can attach to them.
    xctest_classes = set()
    for text in cleaned_files:
        depth = 0
        for line in text.splitlines():
            if depth == 0:
                m = CLASS_RE.match(line)
                if m:
                    xctest_classes.add(m.group(1))
            for ch in line:
                if ch == "{":
                    depth += 1
                elif ch == "}":
                    depth = max(0, depth - 1)

    # Pass 2: collect test methods declared directly in each XCTestCase (or its top-level extension).
    found = []
    for text in cleaned_files:
        depth = 0
        active_class = None  # (class_name, body_depth)
        pending_class = None
        for line in text.splitlines():
            if active_class is None and depth == 0:
                m = CLASS_RE.match(line)
                if m:
                    pending_class = m.group(1)
                else:
                    em = EXTENSION_RE.match(line)
                    if em and em.group(1) in xctest_classes:
                        pending_class = em.group(1)
                    elif OTHER_TYPE_RE.match(line):
                        pending_class = None
            elif active_class is not None and depth == active_class[1]:
                mm = METHOD_RE.match(line)
                if mm:
                    found.append(f"{active_class[0]}/{mm.group(1)}")

            for ch in line:
                if ch == "{":
                    depth += 1
                    if pending_class is not None and depth == 1:
                        active_class = (pending_class, 1)
                        pending_class = None
                elif ch == "}":
                    depth = max(0, depth - 1)
                    if active_class is not None and depth < active_class[1]:
                        active_class = None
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


def _read_duration_table(path, family):
    if not path or not os.path.exists(path):
        return {}
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        if not isinstance(data, dict):
            return {}
        table = data.get(family, {})
        if not isinstance(table, dict):
            return {}
        return {
            k: float(v)
            for k, v in table.items()
            if isinstance(k, str) and isinstance(v, (int, float)) and v >= 0
        }
    except (OSError, ValueError, AttributeError):
        return {}


def load_durations(path, family, baseline_path=None):
    """Load per-test durations for `family`, merging baseline weights under measured cache values."""
    merged = _read_duration_table(baseline_path, family) if baseline_path else {}
    merged.update(_read_duration_table(path, family))
    return merged


def split(units, shards, durations):
    """[(load, [units])] for `shards` bins, longest first (LPT) onto the least-loaded bin."""
    bins = [[0.0, []] for _ in range(shards)]
    for unit in sorted(units, key=lambda u: (-durations.get(u, DEFAULT_SECONDS), u)):
        target = min(bins, key=lambda b: b[0])
        target[0] += durations.get(unit, DEFAULT_SECONDS)
        target[1].append(unit)
    return bins


def plan_shards_detail(entry, target, sources, shards, durations):
    """Return `(args_per_shard, bin_loads, total_units)` for the planned shards."""
    units = plan_units(entry, sources)
    if shards <= 1 or len(units) <= 1:
        total = round(sum(durations.get(u, DEFAULT_SECONDS) for u in units), 1)
        return [[]], [total], len(units)
    bins = split(units, min(shards, len(units)), durations)
    # The least-loaded bin runs the plan minus the others: it also carries the unit-test target and
    # anything the scan missed.
    rest = min(range(len(bins)), key=lambda i: bins[i][0])
    paired = []
    for i, (load, mine) in enumerate(bins):
        if i == rest:
            others = [u for j, b in enumerate(bins) if j != i for u in b[1]]
            paired.append((0, round(load, 1), [f"-skip-testing:{target}/{u}" for u in sorted(others)]))
        elif mine:
            paired.append((1, round(load, 1), [f"-only-testing:{target}/{u}" for u in sorted(mine)]))
    # The catch-all shard first, so callers can treat shard 1 as "the plan".
    paired.sort(key=lambda item: item[0])
    return [item[2] for item in paired], [item[1] for item in paired], len(units)


def plan_args(entry, target, sources, shards, durations):
    """Lists of xcodebuild arguments, one per shard that has work."""
    args_list, _, _ = plan_shards_detail(entry, target, sources, shards, durations)
    return args_list


def record(results, path, family, target, alpha=0.5):
    """Folds per-test durations of one result bundle into the cache (moving average).

    Records `Passed`, `Expected Failure`, and `Skipped` cases so opt-in and opposite-family
    `XCTSkip` tests converge to their true sub-second cost instead of staying at `DEFAULT_SECONDS`.
    """
    measured = {}

    def walk(node, bundle):
        kind = node.get("nodeType")
        if kind in ("UI test bundle", "Unit test bundle"):
            bundle = node.get("name")
        if kind == "Test Case" and bundle == target:
            ident = strip_parens(node.get("nodeIdentifier", ""))
            secs = node.get("durationInSeconds")
            result = node.get("result")
            if IDENT_RE.match(ident):
                if result in ("Passed", "Expected Failure") and isinstance(secs, (int, float)):
                    measured[ident] = max(measured.get(ident, 0.0), float(secs))
                elif result == "Skipped":
                    skip_secs = max(0.1, float(secs)) if isinstance(secs, (int, float)) else SKIPPED_SECONDS
                    measured[ident] = max(measured.get(ident, 0.0), skip_secs)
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


def _verify_partition(units, shards_args, target):
    """Verify exact 100% partition: zero duplicates, zero omissions, catch-all skips exact union."""
    if not units:
        return False
    if len(shards_args) == 1:
        return shards_args == [[]]
    if not shards_args[0] or not all(a.startswith(f"-skip-testing:{target}/") for a in shards_args[0]):
        return False
    skipped = [a.split(f"-skip-testing:{target}/", 1)[1] for a in shards_args[0]]
    explicit = []
    for shard in shards_args[1:]:
        if not shard or not all(a.startswith(f"-only-testing:{target}/") for a in shard):
            return False
        explicit.extend(a.split(f"-only-testing:{target}/", 1)[1] for a in shard)
    if len(explicit) != len(set(explicit)):
        return False
    if sorted(explicit) != sorted(skipped):
        return False
    unit_set = set(units)
    if not set(explicit).issubset(unit_set):
        return False
    # Catch-all runs unit_set - set(skipped), which must be non-empty when shards >= 2.
    catch_all = unit_set - set(skipped)
    return bool(catch_all) and (catch_all | set(explicit)) == unit_set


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
        with open(os.path.join(src, "Nested.swift"), "w") as f:
            f.write(
                'final class NestedUITests: XCTestCase {\n'
                '    private enum Row {\n'
                '        static let table = "row-}" // }\n'
                '        func testInsideNestedEnum() {}\n'
                '    }\n'
                '    /* nested /* } */ comment */\n'
                '    @MainActor\n'
                '    func testAfterNestedEnum() throws {\n'
                '        let s = "brace } and \\("nested }")"\n'
                '        func testLocalInnerFunc() {}\n'
                '        _ = s\n'
                '    }\n'
                '    private struct Metrics {\n'
                '        let doc = """\n'
                '        }\n'
                '        """\n'
                '        func testInsideNestedStruct() {}\n'
                '    }\n'
                '    func testAfterNestedStruct() {}\n'
                '}\n'
                'extension NestedUITests {\n'
                '    func testFromExtension() {}\n'
                '}\n'
            )
        T = "UITarget"
        full = {"target": {"name": T}}
        smoke = {"target": {"name": T}, "selectedTests": ["AUITests/testOne()", "CUITests/testFour()", "CUITests/testFive()"]}
        skipped = {"target": {"name": T}, "skippedTests": ["BUITests", "CUITests/testFive()", "NestedUITests"]}

        expected_scanned = [
            "AUITests/testOne", "AUITests/testTwo", "BUITests/testThree", "BaseCase/testBase",
            "CUITests/testFive", "CUITests/testFour", "EUITests/testSix",
            "NestedUITests/testAfterNestedEnum", "NestedUITests/testAfterNestedStruct",
            "NestedUITests/testFromExtension",
        ]
        check("source scan handles attributes, nested enum/struct, braces in comments/strings, extensions, "
              "and never leaks decoy nested/local test funcs",
              scan_sources(src) == expected_scanned)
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
        check("full plan, three shards: exact 100% partition with zero duplicates or omissions",
              _verify_partition(plan_units(full, src), three, T))

        cache = os.path.join(tmp, "cache", "d.json")
        baseline = os.path.join(tmp, "baseline.json")
        with open(baseline, "w", encoding="utf-8") as f:
            json.dump({"iphone": {"AUITests/testOne": 90.0, "BUITests/testThree": 12.0}}, f)
        results = {"testNodes": [{"nodeType": "Test Plan", "children": [
            {"nodeType": "Unit test bundle", "name": "Unit", "children": [
                {"nodeType": "Test Case", "nodeIdentifier": "U/testX()", "durationInSeconds": 1, "result": "Passed"}]},
            {"nodeType": "UI test bundle", "name": T, "children": [{"nodeType": "Test Suite", "children": [
                {"nodeType": "Test Case", "nodeIdentifier": "AUITests/testOne()", "durationInSeconds": 40, "result": "Passed"},
                {"nodeType": "Test Case", "nodeIdentifier": "AUITests/testTwo()", "durationInSeconds": 9, "result": "Failed"},
                {"nodeType": "Test Case", "nodeIdentifier": "BUITests/testThree()", "durationInSeconds": 0.04, "result": "Skipped"},
                {"nodeType": "Test Case", "nodeIdentifier": "CUITests/testFour()", "result": "Skipped"}]}]}]}]}
        n1 = record(results, cache, "iphone", T)
        first = load_durations(cache, "iphone")
        results["testNodes"][0]["children"][1]["children"][0]["children"][0]["durationInSeconds"] = 80
        record(results, cache, "iphone", T)
        check("record keeps passed and skipped tests of the UI target only (excludes failed and unit tests)",
              n1 == 3 and first == {"AUITests/testOne": 40.0, "BUITests/testThree": 0.1, "CUITests/testFour": SKIPPED_SECONDS})
        check("record averages with earlier runs and keeps families apart",
              load_durations(cache, "iphone") == {"AUITests/testOne": 60.0, "BUITests/testThree": 0.1, "CUITests/testFour": SKIPPED_SECONDS}
              and load_durations(cache, "ipad") == {})
        merged = load_durations(cache, "iphone", baseline_path=baseline)
        check("measured cache overrides baseline weights while unmeasured tests inherit baseline",
              merged["AUITests/testOne"] == 60.0 and merged["BUITests/testThree"] == 0.1)
        cold = load_durations(None, "iphone", baseline_path=baseline)
        check("cold cache uses baseline weights",
              cold == {"AUITests/testOne": 90.0, "BUITests/testThree": 12.0})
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
        check("a corrupt cache is ignored", load_durations(cache, "iphone") == {} and record(results, cache, "iphone", T) == 3)

    # Real-repository invariant checks when invoked inside the repository checkout.
    repo_root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
    real_sources = os.path.join(repo_root, "Apps", "iOS", "UITests")
    real_plan = os.path.join(repo_root, "Apps", "iOS", "TestPlans", "Full.xctestplan")
    if os.path.isdir(real_sources) and os.path.isfile(real_plan) and os.path.isfile(DEFAULT_BASELINE_PATH):
        real_entry = plan_target(real_plan, "HappyClawUITests")
        real_units = plan_units(real_entry, real_sources)
        swipe_units = [u for u in real_units if u.startswith("HappyClawSwipeAndScrollUITests/")]
        check("real repo scan discovers all HappyClawSwipeAndScrollUITests despite nested enum Row",
              len(swipe_units) >= 13)
        for family in ("iphone", "ipad"):
            base_durs = load_durations(None, family, baseline_path=DEFAULT_BASELINE_PATH)
            check(f"real repo {family} baseline is valid and covers heavy/nested suites",
                  bool(base_durs)
                  and all(IDENT_RE.match(k) and "/" in k and v > 0 for k, v in base_durs.items())
                  and "HappyClawAppLockUITests/testTenConsecutiveUnlocksKeepVisibleMessages" in base_durs
                  and "HappyClawSwipeAndScrollUITests/testFastLeftFlickOnWideTableDoesNotQuote" in base_durs)
            for k in (2, 3, 4):
                args_k, loads_k, count_k = plan_shards_detail(real_entry, "HappyClawUITests", real_sources, k, base_durs)
                check(f"real repo {family} {k}-shard LPT is a 100% duplicate-free partition",
                      count_k == len(real_units) and len(args_k) == k and _verify_partition(real_units, args_k, "HappyClawUITests"))
            # Compare LPT 2-shard max duration against both equal-weight cold split and naive half split.
            _, lpt_loads, _ = plan_shards_detail(real_entry, "HappyClawUITests", real_sources, 2, base_durs)
            weight_of = lambda u: base_durs.get(u, DEFAULT_SECONDS)
            eq_bins = split(real_units, 2, {})
            eq_max = max(sum(weight_of(u) for u in b[1]) for b in eq_bins)
            mid = len(real_units) // 2
            naive_max = max(sum(weight_of(u) for u in real_units[:mid]), sum(weight_of(u) for u in real_units[mid:]))
            lpt_max = max(lpt_loads)
            lpt_spread = max(lpt_loads) - min(lpt_loads)
            check(f"real repo {family} 2-shard LPT balances tightly (max={lpt_max:.1f}s, spread={lpt_spread:.1f}s < naive={naive_max:.1f}s, eq={eq_max:.1f}s)",
                  lpt_spread <= 30.0 and lpt_max < eq_max and lpt_max < naive_max)
        smoke_plan = os.path.join(repo_root, "Apps", "iOS", "TestPlans", "Smoke.xctestplan")
        if os.path.isfile(smoke_plan):
            smoke_entry = plan_target(smoke_plan, "HappyClawUITests")
            smoke_units = plan_units(smoke_entry, real_sources)
            iphone_base = load_durations(None, "iphone", baseline_path=DEFAULT_BASELINE_PATH)
            smoke_args, smoke_loads, smoke_count = plan_shards_detail(smoke_entry, "HappyClawUITests", real_sources, 2, iphone_base)
            check("real repo Smoke plan 2-shard LPT is a 100% partition with balanced loads",
                  smoke_count == len(smoke_units) and len(smoke_args) == 2
                  and _verify_partition(smoke_units, smoke_args, "HappyClawUITests")
                  and (max(smoke_loads) - min(smoke_loads)) <= 20.0)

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
    p.add_argument("--baseline", default=DEFAULT_BASELINE_PATH)
    p.add_argument("--family", default="iphone")
    sub.add_parser("flaky")
    r = sub.add_parser("record")
    r.add_argument("--durations", required=True)
    r.add_argument("--family", default="iphone")
    r.add_argument("--target", required=True)
    args = parser.parse_args()
    if args.cmd == "plan":
        entry = plan_target(args.plan, args.target)
        baseline_path = args.baseline if args.baseline else None
        durations = load_durations(args.durations, args.family, baseline_path=baseline_path)
        shards_args, loads, total_units = plan_shards_detail(entry, args.target, args.sources, args.shards, durations)
        if len(shards_args) > 1:
            plan_name = os.path.basename(args.plan)
            loads_str = ", ".join(f"{x:.1f}s" for x in loads)
            print(
                f"ui_test_shards: plan={plan_name} family={args.family} units={total_units} "
                f"shards={len(shards_args)} est=[{loads_str}] max={max(loads):.1f}s",
                file=sys.stderr,
            )
        for shard in shards_args:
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
