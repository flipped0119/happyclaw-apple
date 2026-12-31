#!/usr/bin/env python3
"""Static performance guards for HappyClaw Apple production Swift sources.

Checks production Swift files under `Apps/` and `Packages/*/Sources/` (excluding `*Tests*`,
`*UITests*`, `Packages/HappyClawDemo/`, `.build/`, and `DerivedData/`):

1. `unbounded-nscache`: every `NSCache` declaration must configure `countLimit` or
   `totalCostLimit` (either in its initializer closure or on the property/local variable).
2. `formatter-instance`: forbids hot-path temporary construction of Foundation formatters
   (`DateFormatter`, `ISO8601DateFormatter`, `NumberFormatter`, `ByteCountFormatter`,
   `DateComponentsFormatter`, `RelativeDateTimeFormatter`, `MeasurementFormatter`) outside a
   `static` / `lazy` initializer (supports `// perf-ok: <reason>`).
3. `defaults-synchronize`: forbids `UserDefaults.synchronize()` (blocks on `cfprefsd`).
4. `unpaused-animation`: forbids `TimelineView(.animation)` without a `paused:` parameter.
5. `window-frame`: ratchet baseline for `.frame(in: .global)` (`ci/perf-guards-baseline.json`),
   allowing existing baselined sites or `// perf-ok: <reason>` while blocking new unannotated
   hot-path global coordinate reads.

Usage:
  python3 -I ci/check_perf_guards.py              run checks against current repo
  python3 -I ci/check_perf_guards.py --list       list all counted violations/ratchet sites
  python3 -I ci/check_perf_guards.py --update     tighten ratchet baseline downward only
  python3 -I ci/check_perf_guards.py --self-test  run built-in unit tests
"""

from collections import Counter
import json
from pathlib import Path
import re
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
BASELINE_PATH = Path(__file__).resolve().with_name("perf-guards-baseline.json")

PERF_OK_RE = re.compile(r"//\s*perf-ok:\s*\S")

FORMATTER_RE = re.compile(
    r"\b(?:DateFormatter|ISO8601DateFormatter|NumberFormatter|ByteCountFormatter|"
    r"DateComponentsFormatter|RelativeDateTimeFormatter|MeasurementFormatter)\s*\(\s*\)"
)
DEFAULTS_SYNC_RE = re.compile(
    r"(?:\bUserDefaults\b[^\n]*|\b[A-Za-z_][A-Za-z0-9_]*[Dd]efaults\b)\s*\.\s*synchronize\s*\(\s*\)"
)
UNPAUSED_TIMELINE_RE = re.compile(
    r"\bTimelineView\s*\(\s*\.animation(?:\s*\((?![^()\n]*\bpaused\s*:)[^()\n]*\))?\s*\)"
)
GLOBAL_FRAME_RE = re.compile(r"\.\s*frame\s*\(\s*in\s*:\s*\.global\s*\)")

# Pattern rules: non-ratchet rules fail on any hit; ratchet rules compare against baseline JSON.
IMMEDIATE_RULES = {
    "formatter-instance": FORMATTER_RE,
    "defaults-synchronize": DEFAULTS_SYNC_RE,
    "unpaused-animation": UNPAUSED_TIMELINE_RE,
}
RATCHET_RULES = {
    "window-frame": GLOBAL_FRAME_RE,
}

STATIC_DECL_RE = re.compile(r"\b(?:static|lazy)\s+(?:let|var)\b")
SCOPE_BOUNDARY_RE = re.compile(
    r"\b(?:func|init|deinit|subscript|struct|class|enum|actor|extension|protocol)\b|"
    r"\bvar\s+body\s*:"
)

CACHE_CLOSURE_DECL_RE = re.compile(
    r"\b(?:let|var)\s+(\w+)\s*:\s*NSCache\s*<[^=\n]*>\s*=\s*\{"
)
CACHE_DIRECT_DECL_RE = re.compile(
    r"\b(?:let|var)\s+(\w+)\s*(?::\s*NSCache\s*<[^=\n]*>\s*)?=\s*NSCache\s*<"
)
CACHE_LIMIT_RE = re.compile(r"\.\s*(?:countLimit|totalCostLimit)\s*=")

EXCLUDED_DIRS = {".build", "DerivedData", "Tests", "UITests", "HappyClawDemo"}


def strip_comments_and_strings(src: str) -> str:
    """Return `src` with Swift comments and string literals replaced by spaces, preserving newlines."""
    out = list(src)
    n = len(src)
    i = 0
    while i < n:
        ch = src[i]
        # Line comment //
        if ch == "/" and i + 1 < n and src[i + 1] == "/":
            while i < n and src[i] != "\n":
                out[i] = " "
                i += 1
            continue
        # Nested block comment /* ... */
        if ch == "/" and i + 1 < n and src[i + 1] == "*":
            depth = 1
            out[i] = " "
            out[i + 1] = " "
            i += 2
            while i < n and depth > 0:
                if src[i] == "/" and i + 1 < n and src[i + 1] == "*":
                    depth += 1
                    out[i] = " "
                    out[i + 1] = " "
                    i += 2
                elif src[i] == "*" and i + 1 < n and src[i + 1] == "/":
                    depth -= 1
                    out[i] = " "
                    out[i + 1] = " "
                    i += 2
                else:
                    if src[i] != "\n":
                        out[i] = " "
                    i += 1
            continue
        # Raw / multiline / standard string literals
        if ch == "#" or ch == '"':
            hashes = 0
            j = i
            while j < n and src[j] == "#":
                hashes += 1
                j += 1
            if j < n and src[j] == '"':
                is_multiline = j + 2 < n and src[j : j + 3] == '"""'
                delim_len = 3 if is_multiline else 1
                end_delim = ('"""' if is_multiline else '"') + ("#" * hashes)
                for k in range(i, j + delim_len):
                    out[k] = " "
                i = j + delim_len
                while i < n:
                    if src.startswith(end_delim, i):
                        for k in range(i, i + len(end_delim)):
                            out[k] = " "
                        i += len(end_delim)
                        break
                    # Handle backslash escape when no raw hashes or matching hash count
                    if src[i] == "\\" and i + 1 + hashes < n and src[i + 1 : i + 1 + hashes] == "#" * hashes:
                        for k in range(i, min(n, i + 2 + hashes)):
                            if out[k] != "\n":
                                out[k] = " "
                        i += 2 + hashes
                        continue
                    if out[i] != "\n":
                        out[i] = " "
                    i += 1
                continue
        i += 1
    return "".join(out)


def find_matching_brace(code: str, open_idx: int) -> int:
    """Return index of matching `}` for `{` at `open_idx`, or len(code) if unclosed."""
    depth = 0
    for i in range(open_idx, len(code)):
        if code[i] == "{":
            depth += 1
        elif code[i] == "}":
            depth -= 1
            if depth == 0:
                return i
    return len(code)


def is_in_static_initializer(code_lines: list[str], line_index: int) -> bool:
    """True when `line_index` (0-based) is on or inside a `static`/`lazy` property initializer."""
    if STATIC_DECL_RE.search(code_lines[line_index]):
        return True
    if SCOPE_BOUNDARY_RE.search(code_lines[line_index]):
        return False
    # Walk upward until a function/type boundary or up to 15 lines looking for static/lazy initializer.
    limit = max(0, line_index - 15)
    for idx in range(line_index - 1, limit - 1, -1):
        row = code_lines[idx]
        if STATIC_DECL_RE.search(row):
            return True
        if SCOPE_BOUNDARY_RE.search(row):
            return False
    return False


def find_unbounded_caches(src: str) -> list[tuple[str, int]]:
    """Return `[(name, line)]` for each `NSCache` lacking `countLimit` or `totalCostLimit`."""
    raw_lines = src.splitlines()
    code = strip_comments_and_strings(src)
    code_lines = code.splitlines()
    covered_spans: list[tuple[int, int]] = []
    unbounded: list[tuple[str, int]] = []

    # 1. Closure-initialized properties: `let cache: NSCache<K, V> = { ... }()`
    for m in CACHE_CLOSURE_DECL_RE.finditer(code):
        name = m.group(1)
        brace_open = m.end() - 1
        brace_close = find_matching_brace(code, brace_open)
        body = code[brace_open : brace_close + 1]
        line = code.count("\n", 0, m.start()) + 1
        covered_spans.append((brace_open, brace_close + 1))
        if PERF_OK_RE.search(raw_lines[line - 1]):
            continue
        if CACHE_LIMIT_RE.search(body):
            continue
        # Fallback: property configured elsewhere in the file (e.g., init).
        if re.search(rf"\b{re.escape(name)}\s*\.\s*(?:countLimit|totalCostLimit)\s*=", code):
            continue
        unbounded.append((name, line))

    # 2. Direct constructions: `let cache = NSCache<K, V>()`
    # Mask covered closure spans so local variables inside a bounded closure never mask an unrelated declaration.
    outside_closures = list(code)
    for start, end in covered_spans:
        for idx in range(start, min(end, len(outside_closures))):
            if outside_closures[idx] != "\n":
                outside_closures[idx] = " "
    code_outside_closures = "".join(outside_closures)

    for m in CACHE_DIRECT_DECL_RE.finditer(code):
        if any(start <= m.start() < end for start, end in covered_spans):
            continue
        name = m.group(1)
        line = code.count("\n", 0, m.start()) + 1
        if PERF_OK_RE.search(raw_lines[line - 1]):
            continue
        # Check the local window (25 lines after declaration) first, then property setup outside closures.
        window = "\n".join(code_lines[line - 1 : min(len(code_lines), line + 25)])
        limit_on_name = re.compile(rf"\b{re.escape(name)}\s*\.\s*(?:countLimit|totalCostLimit)\s*=")
        if limit_on_name.search(window):
            continue
        if limit_on_name.search(code_outside_closures):
            continue
        unbounded.append((name, line))

    return sorted(unbounded, key=lambda x: (x[1], x[0]))


def find_pattern_hits(src: str) -> tuple[list[tuple[str, int]], list[tuple[str, int]]]:
    """Return `(immediate_hits, ratchet_hits)` as lists of `(rule, line)`."""
    raw_lines = src.splitlines()
    code = strip_comments_and_strings(src)
    code_lines = code.splitlines()
    immediate: list[tuple[str, int]] = []
    ratchet: list[tuple[str, int]] = []

    for rule, pattern in IMMEDIATE_RULES.items():
        for m in pattern.finditer(code):
            line = code.count("\n", 0, m.start()) + 1
            if PERF_OK_RE.search(raw_lines[line - 1]):
                continue
            if rule == "formatter-instance" and is_in_static_initializer(code_lines, line - 1):
                continue
            immediate.append((rule, line))

    for rule, pattern in RATCHET_RULES.items():
        for m in pattern.finditer(code):
            line = code.count("\n", 0, m.start()) + 1
            if PERF_OK_RE.search(raw_lines[line - 1]):
                continue
            ratchet.append((rule, line))

    immediate.sort(key=lambda x: (x[1], x[0]))
    ratchet.sort(key=lambda x: (x[1], x[0]))
    return immediate, ratchet


def production_swift_files(root: Path) -> list[Path]:
    """Yield repo-relative paths of all production Swift files."""
    files: list[Path] = []
    for top in ("Apps", "Packages"):
        base = root / top
        if not base.is_dir():
            continue
        for path in base.rglob("*.swift"):
            rel = path.relative_to(root)
            parts = set(rel.parts)
            if EXCLUDED_DIRS.intersection(parts):
                continue
            if any(part.endswith("Tests") or part.endswith("UITests") for part in rel.parts):
                continue
            if top == "Packages" and "Sources" not in rel.parts:
                continue
            files.append(rel)
    return sorted(files)


def scan_repo(root: Path) -> tuple[list[str], dict[str, dict[str, int]], list[str]]:
    """Scan `root`.

    Returns `(immediate_violations, ratchet_counts, ratchet_sites)`.
    """
    violations: list[str] = []
    ratchet_counts: dict[str, dict[str, int]] = {}
    ratchet_sites: list[str] = []

    for rel in production_swift_files(root):
        text = (root / rel).read_text(encoding="utf-8", errors="replace")
        posix = rel.as_posix()

        for name, line in find_unbounded_caches(text):
            violations.append(f"{posix}:{line} unbounded-nscache ({name})")

        immediate, ratchet = find_pattern_hits(text)
        for rule, line in immediate:
            violations.append(f"{posix}:{line} {rule}")
        if ratchet:
            ratchet_counts[posix] = dict(sorted(Counter(rule for rule, _ in ratchet).items()))
            for rule, line in ratchet:
                ratchet_sites.append(f"{posix}:{line} {rule}")

    return violations, dict(sorted(ratchet_counts.items())), ratchet_sites


def compare_ratchet(
    counts: dict[str, dict[str, int]],
    baseline: dict[str, dict[str, int]],
) -> tuple[list[str], list[str]]:
    """Return `(grown, shrunk)` comparing current ratchet counts against baseline."""
    grown: list[str] = []
    shrunk: list[str] = []
    for f in sorted(set(counts) | set(baseline)):
        now, was = counts.get(f, {}), baseline.get(f, {})
        for rule in sorted(set(now) | set(was)):
            n, w = now.get(rule, 0), was.get(rule, 0)
            if n > w:
                grown.append(f"{f}: {rule} {w} -> {n}")
            elif n < w:
                shrunk.append(f"{f}: {rule} {w} -> {n}")
    return grown, shrunk


def load_baseline(path: Path = BASELINE_PATH) -> dict[str, dict[str, int]]:
    if not path.is_file():
        return {}
    return json.loads(path.read_text(encoding="utf-8"))


def check_repo(root: Path = ROOT, baseline_path: Path = BASELINE_PATH) -> int:
    violations, counts, _ = scan_repo(root)
    baseline = load_baseline(baseline_path)
    grown, shrunk = compare_ratchet(counts, baseline)

    ok = True
    if violations:
        print("ERROR: Performance guard violations found:", file=sys.stderr)
        for item in violations:
            print(f"  {item}", file=sys.stderr)
        ok = False
    if grown:
        print(
            "ERROR: Performance ratchet baseline exceeded (remove the call or annotate `// perf-ok: <reason>`):",
            file=sys.stderr,
        )
        for item in grown:
            print(f"  {item}", file=sys.stderr)
        ok = False
    if shrunk:
        print(
            "NOTE: Performance ratchet sites decreased; run `python3 -I ci/check_perf_guards.py --update` to tighten baseline:",
            file=sys.stderr,
        )
        for item in shrunk:
            print(f"  {item}", file=sys.stderr)

    if ok:
        print("Performance guards passed.")
        return 0
    return 1


def update_baseline(root: Path = ROOT, baseline_path: Path = BASELINE_PATH) -> int:
    violations, counts, _ = scan_repo(root)
    if violations:
        print("Refusing to update baseline while immediate violations exist:", file=sys.stderr)
        for item in violations:
            print(f"  {item}", file=sys.stderr)
        return 1
    baseline = load_baseline(baseline_path)
    grown, _ = compare_ratchet(counts, baseline)
    if grown:
        print("Refusing to raise performance ratchet baseline:", file=sys.stderr)
        for item in grown:
            print(f"  {item}", file=sys.stderr)
        return 1
    baseline_path.write_text(
        json.dumps(counts, indent=2, sort_keys=True, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    total = sum(sum(r.values()) for r in counts.values())
    print(f"Updated {baseline_path.name}: {total} ratchet site(s) in {len(counts)} file(s).")
    return 0


class PerfGuardTests(unittest.TestCase):
    def test_nscache_bounds(self):
        self.assertEqual(
            find_unbounded_caches("private let images = NSCache<NSString, NSData>()"),
            [("images", 1)],
        )
        self.assertEqual(
            find_unbounded_caches(
                "private let images = NSCache<NSString, NSData>()\n"
                "init() { images.countLimit = 64 }"
            ),
            [],
        )
        self.assertEqual(
            find_unbounded_caches(
                "private let cache: NSCache<NSString, NSData> = {\n"
                "    let cache = NSCache<NSString, NSData>()\n"
                "    cache.countLimit = 80\n"
                "    cache.totalCostLimit = 1024\n"
                "    return cache\n"
                "}()"
            ),
            [],
        )
        self.assertEqual(
            find_unbounded_caches(
                "private let cache: NSCache<NSString, NSData> = {\n"
                "    let c = NSCache<NSString, NSData>()\n"
                "    return c\n"
                "}()"
            ),
            [("cache", 1)],
        )
        self.assertEqual(
            find_unbounded_caches(
                "private let images = NSCache<NSString, NSData>() // perf-ok: bounded by custom eviction"
            ),
            [],
        )
        self.assertEqual(
            find_unbounded_caches("// private let cache = NSCache<NSString, NSData>()\nlet s = \"NSCache<A, B>()\""),
            [],
        )

    def test_formatters(self):
        imm, _ = find_pattern_hits("func f() { let d = DateFormatter() }")
        self.assertEqual(imm, [("formatter-instance", 1)])

        imm, _ = find_pattern_hits("func f() { let iso = ISO8601DateFormatter() }")
        self.assertEqual(imm, [("formatter-instance", 1)])

        imm, _ = find_pattern_hits("func f() { let n = NumberFormatter(); let b = ByteCountFormatter() }")
        self.assertEqual(imm, [("formatter-instance", 1), ("formatter-instance", 1)])

        # Static & lazy initializers are allowed (including multi-line static closures)
        imm, _ = find_pattern_hits(
            "private static let iso = ISO8601DateFormatter()\n"
            "private nonisolated(unsafe) static let fmts: [DateFormatter] = [\n"
            "    \"yyyy\"\n"
            "].map { fmt in\n"
            "    let f = DateFormatter()\n"
            "    f.dateFormat = fmt\n"
            "    return f\n"
            "}\n"
        )
        self.assertEqual(imm, [])

        # Function right after a static let must NOT inherit the static context
        imm, _ = find_pattern_hits(
            "private static let x = 1\n"
            "func parse() { let f = ISO8601DateFormatter() }\n"
        )
        self.assertEqual(imm, [("formatter-instance", 2)])

        # Static class method on ByteCountFormatter is allowed (not constructor)
        imm, _ = find_pattern_hits("let s = ByteCountFormatter.string(fromByteCount: 10, countStyle: .file)")
        self.assertEqual(imm, [])

        # perf-ok requires non-empty reason
        imm, _ = find_pattern_hits("func f() { let d = DateFormatter() // perf-ok: cold export once\n}")
        self.assertEqual(imm, [])
        imm, _ = find_pattern_hits("func f() { let d = DateFormatter() // perf-ok:\n}")
        self.assertEqual(imm, [("formatter-instance", 1)])

    def test_defaults_synchronize(self):
        imm, _ = find_pattern_hits("UserDefaults.standard.synchronize()")
        self.assertEqual(imm, [("defaults-synchronize", 1)])

        imm, _ = find_pattern_hits("userDefaults.synchronize()")
        self.assertEqual(imm, [("defaults-synchronize", 1)])

        # Cloud KVS `store.synchronize()` is NOT UserDefaults
        imm, _ = find_pattern_hits("_ = store.synchronize()\n_ = storage.synchronize()")
        self.assertEqual(imm, [])

    def test_timeline_animation(self):
        imm, _ = find_pattern_hits("TimelineView(.animation) { _ in }")
        self.assertEqual(imm, [("unpaused-animation", 1)])

        imm, _ = find_pattern_hits("TimelineView(.animation(minimumInterval: 1 / 30)) { _ in }")
        self.assertEqual(imm, [("unpaused-animation", 1)])

        imm, _ = find_pattern_hits("TimelineView(.animation(minimumInterval: 1 / 60, paused: isHidden)) { _ in }")
        self.assertEqual(imm, [])

        imm, _ = find_pattern_hits("TimelineView(.periodic(from: .now, by: 1)) { _ in }")
        self.assertEqual(imm, [])

    def test_global_frame_ratchet(self):
        _, rat = find_pattern_hits(".onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { _ in }")
        self.assertEqual(rat, [("window-frame", 1)])

        _, rat = find_pattern_hits("let r = proxy.frame(in: .named(\"row\"))")
        self.assertEqual(rat, [])

        _, rat = find_pattern_hits("let r = proxy.frame(in: .global) // perf-ok: floating toast hit-test")
        self.assertEqual(rat, [])

        self.assertEqual(
            compare_ratchet({"a.swift": {"window-frame": 2}}, {"a.swift": {"window-frame": 1}}),
            (["a.swift: window-frame 1 -> 2"], []),
        )
        self.assertEqual(
            compare_ratchet({}, {"a.swift": {"window-frame": 1}}),
            ([], ["a.swift: window-frame 1 -> 0"]),
        )

    def test_nested_comments_and_strings_ignored(self):
        src = (
            '/* outer /* UserDefaults.standard.synchronize() */ TimelineView(.animation) */\n'
            'let msg = "DateFormatter() .frame(in: .global)"\n'
            'let raw = #"ISO8601DateFormatter()"#\n'
        )
        imm, rat = find_pattern_hits(src)
        self.assertEqual(imm, [])
        self.assertEqual(rat, [])

    def test_repo_exclusion_and_end_to_end_check(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "Packages/HappyClawKit/Sources/HappyClawKit").mkdir(parents=True)
            (root / "Packages/HappyClawKit/Tests/HappyClawKitTests").mkdir(parents=True)
            (root / "Packages/HappyClawDemo/Sources/HappyClawDemo").mkdir(parents=True)

            # Demo & Tests violations are excluded
            (root / "Packages/HappyClawKit/Tests/HappyClawKitTests/T.swift").write_text(
                "let f = DateFormatter()\nUserDefaults.standard.synchronize()\n",
                encoding="utf-8",
            )
            (root / "Packages/HappyClawDemo/Sources/HappyClawDemo/D.swift").write_text(
                "let f = DateFormatter()\n",
                encoding="utf-8",
            )
            (root / "Packages/HappyClawKit/Sources/HappyClawKit/Good.swift").write_text(
                "let x = proxy.frame(in: .global)\n",
                encoding="utf-8",
            )
            baseline = root / "baseline.json"
            baseline.write_text(
                json.dumps({"Packages/HappyClawKit/Sources/HappyClawKit/Good.swift": {"window-frame": 1}}),
                encoding="utf-8",
            )
            self.assertEqual(check_repo(root, baseline), 0)

            # Adding a second unannotated global frame fails the ratchet
            (root / "Packages/HappyClawKit/Sources/HappyClawKit/Good.swift").write_text(
                "let x = proxy.frame(in: .global)\nlet y = proxy.frame(in: .global)\n",
                encoding="utf-8",
            )
            self.assertEqual(check_repo(root, baseline), 1)


if __name__ == "__main__":
    args = sys.argv[1:]
    if args == ["--self-test"]:
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(PerfGuardTests)
        result = unittest.TextTestRunner(verbosity=2).run(suite)
        sys.exit(0 if result.wasSuccessful() else 1)
    if args == ["--list"]:
        violations, _, ratchet_sites = scan_repo(ROOT)
        for line in violations + ratchet_sites:
            print(line)
        sys.exit(0)
    if args == ["--update"]:
        sys.exit(update_baseline(ROOT, BASELINE_PATH))
    if args:
        print(f"Unknown arguments: {' '.join(args)}", file=sys.stderr)
        sys.exit(2)
    sys.exit(check_repo(ROOT, BASELINE_PATH))
