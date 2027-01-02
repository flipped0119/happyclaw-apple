#!/usr/bin/env python3
"""Static crash-safety and Apple-platform L1 guards for HappyClaw Apple.

Checks Swift sources across Apps/ and Packages/ (zero external dependencies):

1. `no-uikit-split-view`:
   Forbids `UISplitViewController` and `NavigationSplitView` on UIKit/iOS compilation paths
   (macOS-only `#if os(macOS)` / `#if canImport(AppKit)` / `#if !canImport(UIKit)` blocks
   and `Apps/macOS/` are permitted; existing legacy bridge files remain allowlisted for
   type references only and still forbid instantiation/subclassing). Prevents iOS 27.3.1
   `_UISplitViewControllerAdaptiveImpl._solveLayout` 4 GB OOM infinite layout loops.

2. `transferable-filename-sanitization`:
   - Every `.fileExporter(... defaultFilename:)` in production code must sanitize its
     filename via `HCTransferableFilename.sanitize(...)` / `sanitizeBase(...)` or pass a
     safe, non-empty static string literal (no interpolation, path separators, or all-dot
     names).
   - Every exporting `DataRepresentation` / `FileRepresentation` must chain
     `.suggestedFileName` (and must not pass `nil` or an unsafe literal).
   Prevents iOS 27.3 `NSFileWrapper` `NSInvalidArgumentException` SIGABRT crashes.

3. `no-available-in-toolbar-builder`:
   Scans every `@ToolbarContentBuilder` declaration body (excluding function parameter
   attributes such as `func hcToolbar(@ToolbarContentBuilder content: ...)`). Rejects
   `#available(...)` / `#unavailable(...)` inside the builder body to prevent Release `-O`
   missing `ToolbarContentBuilder.buildLimitedAvailability` symbol link failures.

4. `guard-unuser-notification-center`:
   Forbids production code outside `UserNotificationCenterAvailability.swift` from calling
   `UNUserNotificationCenter.current()` without a dominating positive
   `UserNotificationCenterAvailability.isAvailable()` guard in the enclosing function/scope.
   Prevents uncatchable Obj-C `NSInternalInconsistencyException` crashes in hostless `xctest`.

5. `tests-debug-symbol-guard`:
   Extracts public/internal types, functions, properties, and enum cases declared exclusively
   inside `#if DEBUG` blocks in production `Sources/`, and verifies every reference to those
   symbols in `Tests/` / `UITests/` is also guarded by `#if DEBUG`. Prevents Release `-O`
   test compilation failures.

Usage:
  python3 -I ci/check_apple_crash_guards.py                  run all 5 guards on repo
  python3 -I ci/check_apple_crash_guards.py --root <dir>     run all 5 guards on <dir>
  python3 -I ci/check_apple_crash_guards.py --rule <id>      run a single guard rule
  python3 -I ci/check_apple_crash_guards.py --self-test      run built-in unit self-tests
"""

from __future__ import annotations

import argparse
from dataclasses import dataclass
from pathlib import Path
import re
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent

EXCLUDED_DIRS = frozenset({".build", "DerivedData"})

# Legacy UIKit gesture bridge files that hold type-only references to `UISplitViewController`
# (never instantiate or subclass it). New files must not reference `UISplitViewController`.
LEGACY_UISPLIT_BRIDGE_FILES = frozenset(
    {
        "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/SidebarInteractiveSwipeCollapse.swift",
        "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/SidebarInteractiveSwipeCollapse+Gestures.swift",
    }
)

# File implementing `UserNotificationCenterAvailability` itself.
UN_AVAILABILITY_ALLOWLIST_FILES = frozenset(
    {
        "Packages/HappyClawCore/Sources/HappyClawCore/UserNotificationCenterAvailability.swift",
    }
)

RULE_IDS = (
    "no-uikit-split-view",
    "transferable-filename-sanitization",
    "no-available-in-toolbar-builder",
    "guard-unuser-notification-center",
    "tests-debug-symbol-guard",
)

# 3-valued logic constants for `#if` compilation-condition evaluation.
_FALSE = 0
_TRUE = 1
_UNKNOWN = 2

UIKIT_COMPILATION_ENV: dict[str, int] = {
    "os(iOS)": _TRUE,
    "canImport(UIKit)": _TRUE,
    "os(macOS)": _FALSE,
    "canImport(AppKit)": _FALSE,
    "os(watchOS)": _FALSE,
    "os(tvOS)": _FALSE,
    "os(visionOS)": _FALSE,
    "os(Linux)": _FALSE,
    "os(Windows)": _FALSE,
}


@dataclass(frozen=True)
class Violation:
    rule: str
    path: str
    line: int
    message: str
    fix: str

    def format(self) -> str:
        return f"{self.path}:{self.line}: [{self.rule}] {self.message}\n  Fix: {self.fix}"


# ---------------------------------------------------------------------------
# Swift lexical helpers (comments, strings, extended regexes, delimiters)
# ---------------------------------------------------------------------------


def _scan_swift(
    src: str,
    out: list[str],
    start: int,
    end: int,
    *,
    strip_strings: bool,
    stop_on_close_paren: bool = False,
) -> int:
    """Strip Swift comments (and optionally strings/regexes) while preserving line numbers."""
    i = start
    paren_depth = 0
    while i < end:
        ch = src[i]
        if stop_on_close_paren:
            if ch == "(":
                paren_depth += 1
            elif ch == ")":
                if paren_depth == 0:
                    if strip_strings:
                        out[i] = " "
                    return i + 1
                paren_depth -= 1

        # Line comment //
        if ch == "/" and i + 1 < end and src[i + 1] == "/":
            while i < end and src[i] != "\n":
                out[i] = " "
                i += 1
            continue

        # Nested block comment /* ... */
        if ch == "/" and i + 1 < end and src[i + 1] == "*":
            depth = 1
            out[i] = " "
            out[i + 1] = " "
            i += 2
            while i < end and depth > 0:
                if src[i] == "/" and i + 1 < end and src[i + 1] == "*":
                    depth += 1
                    out[i] = " "
                    out[i + 1] = " "
                    i += 2
                elif src[i] == "*" and i + 1 < end and src[i + 1] == "/":
                    depth -= 1
                    out[i] = " "
                    out[i + 1] = " "
                    i += 2
                else:
                    if src[i] != "\n":
                        out[i] = " "
                    i += 1
            continue

        # Extended regex literal #/.../# or raw/standard/multiline string literal
        if ch == "#" or ch == '"':
            hashes = 0
            j = i
            while j < end and src[j] == "#":
                hashes += 1
                j += 1

            # Extended regex literal: #/.../#
            if hashes > 0 and j < end and src[j] == "/":
                end_delim = "/" + ("#" * hashes)
                close = src.find(end_delim, j + 1, end)
                if close != -1:
                    span_end = close + len(end_delim)
                    if strip_strings:
                        for k in range(i, span_end):
                            if out[k] != "\n":
                                out[k] = " "
                    i = span_end
                    continue

            # String literal: "...", """...""", #"..."#, #"""..."""#
            if j < end and src[j] == '"':
                is_multiline = j + 2 < end and src[j : j + 3] == '"""'
                delim_len = 3 if is_multiline else 1
                end_delim = ('"""' if is_multiline else '"') + ("#" * hashes)
                if strip_strings:
                    for k in range(i, j + delim_len):
                        out[k] = " "
                i = j + delim_len
                while i < end:
                    if src.startswith(end_delim, i):
                        if strip_strings:
                            for k in range(i, i + len(end_delim)):
                                out[k] = " "
                        i += len(end_delim)
                        break
                    # Escape sequence or Swift string interpolation `\#*(`
                    if src[i] == "\\" and i + 1 + hashes < end and src[i + 1 : i + 1 + hashes] == "#" * hashes:
                        next_idx = i + 1 + hashes
                        if src[next_idx] == "(":
                            if strip_strings:
                                for k in range(i, next_idx + 1):
                                    if out[k] != "\n":
                                        out[k] = " "
                            i = _scan_swift(
                                src,
                                out,
                                next_idx + 1,
                                end,
                                strip_strings=strip_strings,
                                stop_on_close_paren=True,
                            )
                            continue
                        if strip_strings:
                            for k in range(i, min(end, next_idx + 1)):
                                if out[k] != "\n":
                                    out[k] = " "
                        i = next_idx + 1
                        continue
                    if not is_multiline and src[i] == "\n":
                        # Unclosed single-line string: stop scanning this literal at newline
                        break
                    if strip_strings and out[i] != "\n":
                        out[i] = " "
                    i += 1
                continue

        i += 1
    return i


def strip_comments_and_strings(src: str) -> str:
    """Replace comments, regexes, and string literals with spaces, preserving newlines & interpolations."""
    out = list(src)
    _scan_swift(src, out, 0, len(src), strip_strings=True)
    return "".join(out)


def strip_comments_only(src: str) -> str:
    """Replace comments with spaces while keeping string literals intact and preserving newlines."""
    out = list(src)
    _scan_swift(src, out, 0, len(src), strip_strings=False)
    return "".join(out)


def find_matching_delim(code: str, open_idx: int, open_ch: str, close_ch: str) -> int:
    """Return index of matching `close_ch` for `open_ch` at `open_idx`, or `len(code)` if unclosed."""
    depth = 0
    for i in range(open_idx, len(code)):
        ch = code[i]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
            if depth == 0:
                return i
    return len(code)


def enclosing_brace_positions(code: str, pos: int) -> list[int]:
    """Return open `{` indices enclosing `pos`, ordered innermost-first."""
    stack: list[int] = []
    for i in range(pos):
        ch = code[i]
        if ch == "{":
            stack.append(i)
        elif ch == "}" and stack:
            stack.pop()
    stack.reverse()
    return stack


def line_number_at(text: str, pos: int) -> int:
    return text.count("\n", 0, pos) + 1


# ---------------------------------------------------------------------------
# Swift #if / #elseif / #else / #endif 3-valued reachability evaluator
# ---------------------------------------------------------------------------

_COND_DIRECTIVE_RE = re.compile(r"^\s*#(if|elseif|else|endif)\b(.*)$")
_SKIP_DIRECTIVE_RE = re.compile(r"^\s*#(?:if|elseif|else|endif|sourceLocation|warning|error)\b")
_COND_TOKEN_RE = re.compile(r"&&|\|\||!|\(|\)|[A-Za-z_]\w*(?:\s*\([^()]*\))?")
_CAN_IMPORT_RE = re.compile(r"^canImport\s*\(\s*([A-Za-z_]\w*)")
_OS_RE = re.compile(r"^os\s*\(\s*([A-Za-z_]\w*)\s*\)$")


@dataclass(frozen=True)
class _CondDirective:
    line_idx: int
    kw: str
    expr: str
    atoms: frozenset[str]


def _extract_cond_atoms(expr: str) -> frozenset[str]:
    atoms: set[str] = set()
    for tok in _COND_TOKEN_RE.findall(expr):
        if tok in ("&&", "||", "!", "(", ")", "true", "false"):
            continue
        ci = _CAN_IMPORT_RE.match(tok)
        if ci:
            atoms.add(f"canImport({ci.group(1)})")
            continue
        osm = _OS_RE.match(tok)
        if osm:
            atoms.add(f"os({osm.group(1)})")
            continue
        atoms.add(tok)
    return frozenset(atoms)


def _parse_cond_directives(code: str) -> list[_CondDirective]:
    directives: list[_CondDirective] = []
    for idx, line in enumerate(code.splitlines()):
        m = _COND_DIRECTIVE_RE.match(line)
        if m:
            kw, rest = m.group(1), m.group(2).strip()
            atoms = _extract_cond_atoms(rest) if kw in ("if", "elseif") else frozenset()
            directives.append(_CondDirective(line_idx=idx, kw=kw, expr=rest, atoms=atoms))
    return directives


def _eval_lines_reachability(
    directives: list[_CondDirective],
    env: dict[str, int],
    query_lines: list[int],
) -> dict[int, bool]:
    """Evaluate reachability for sorted 0-based `query_lines` under `env`."""
    stack: list[list[bool]] = []
    result: dict[int, bool] = {}
    qi = 0
    nq = len(query_lines)
    for d in directives:
        while qi < nq and query_lines[qi] < d.line_idx:
            result[query_lines[qi]] = all(frame[0] for frame in stack)
            qi += 1
        if qi < nq and query_lines[qi] == d.line_idx:
            result[query_lines[qi]] = False
            qi += 1
        if d.kw == "if":
            val = _eval_condition_expr(d.expr, env)
            stack.append([val != _FALSE, val == _TRUE])
        elif d.kw == "elseif" and stack:
            if stack[-1][1]:
                stack[-1][0] = False
            else:
                val = _eval_condition_expr(d.expr, env)
                stack[-1][0] = val != _FALSE
                stack[-1][1] = val == _TRUE
        elif d.kw == "else" and stack:
            stack[-1][0] = not stack[-1][1]
            stack[-1][1] = True
        elif d.kw == "endif" and stack:
            stack.pop()
        if qi >= nq:
            break
    while qi < nq:
        result[query_lines[qi]] = all(frame[0] for frame in stack)
        qi += 1
    return result


def _branch_stacks_for_lines(
    directives: list[_CondDirective],
    query_lines: list[int],
) -> dict[int, tuple[tuple[int, int], ...]]:
    """Return structural `(block_id, branch_idx)` stacks for sorted 0-based `query_lines`."""
    stack: list[list[int]] = []
    next_block_id = 0
    result: dict[int, tuple[tuple[int, int], ...]] = {}
    qi = 0
    nq = len(query_lines)
    for d in directives:
        while qi < nq and query_lines[qi] < d.line_idx:
            result[query_lines[qi]] = tuple((f[0], f[1]) for f in stack)
            qi += 1
        if qi < nq and query_lines[qi] == d.line_idx:
            result[query_lines[qi]] = tuple((f[0], f[1]) for f in stack)
            qi += 1
        if d.kw == "if":
            stack.append([next_block_id, 0])
            next_block_id += 1
        elif d.kw in ("elseif", "else") and stack:
            stack[-1][1] += 1
        elif d.kw == "endif" and stack:
            stack.pop()
        if qi >= nq:
            break
    while qi < nq:
        result[query_lines[qi]] = tuple((f[0], f[1]) for f in stack)
        qi += 1
    return result


def _collect_scope_cond_atoms(
    directives: list[_CondDirective],
    start_line_idx: int,
    end_line_idx: int,
) -> frozenset[str]:
    """Collect atomic `#if`/`#elseif` conditions that affect lines in `[start_line_idx, end_line_idx]`."""
    open_frames: list[set[str]] = []
    atoms: set[str] = set()
    for d in directives:
        if d.line_idx > end_line_idx:
            break
        if d.kw == "if":
            open_frames.append(set(d.atoms))
        elif d.kw == "elseif" and open_frames:
            open_frames[-1].update(d.atoms)
        elif d.kw == "endif" and open_frames:
            frame_atoms = open_frames.pop()
            if d.line_idx >= start_line_idx:
                atoms.update(frame_atoms)
    for frame_atoms in open_frames:
        atoms.update(frame_atoms)
    return frozenset(atoms)


def _eval_condition_expr(expr: str, env: dict[str, int]) -> int:
    toks = _COND_TOKEN_RE.findall(expr)
    pos = 0

    def parse_or() -> int:
        nonlocal pos
        v = parse_and()
        while pos < len(toks) and toks[pos] == "||":
            pos += 1
            r = parse_and()
            if v == _TRUE or r == _TRUE:
                v = _TRUE
            elif v == _FALSE and r == _FALSE:
                v = _FALSE
            else:
                v = _UNKNOWN
        return v

    def parse_and() -> int:
        nonlocal pos
        v = parse_unary()
        while pos < len(toks) and toks[pos] == "&&":
            pos += 1
            r = parse_unary()
            if v == _FALSE or r == _FALSE:
                v = _FALSE
            elif v == _TRUE and r == _TRUE:
                v = _TRUE
            else:
                v = _UNKNOWN
        return v

    def parse_unary() -> int:
        nonlocal pos
        if pos < len(toks) and toks[pos] == "!":
            pos += 1
            v = parse_unary()
            if v == _TRUE:
                return _FALSE
            if v == _FALSE:
                return _TRUE
            return _UNKNOWN
        return parse_atom()

    def parse_atom() -> int:
        nonlocal pos
        if pos >= len(toks):
            return _UNKNOWN
        tok = toks[pos]
        if tok == "(":
            pos += 1
            v = parse_or()
            if pos < len(toks) and toks[pos] == ")":
                pos += 1
            return v
        pos += 1
        if tok == "true":
            return _TRUE
        if tok == "false":
            return _FALSE
        ci = _CAN_IMPORT_RE.match(tok)
        if ci:
            key = f"canImport({ci.group(1)})"
            return env.get(key, _UNKNOWN)
        osm = _OS_RE.match(tok)
        if osm:
            key = f"os({osm.group(1)})"
            return env.get(key, _UNKNOWN)
        return env.get(tok, _UNKNOWN)

    return parse_or()


def reachable_lines(code: str, env: dict[str, int]) -> list[bool]:
    """Return per-line booleans indicating whether each line is reachable under `env`."""
    # Each stack frame is [branch_possible: bool, prior_taken_certain: bool].
    stack: list[list[bool]] = []
    result: list[bool] = []
    for line in code.splitlines():
        m = _COND_DIRECTIVE_RE.match(line)
        if m:
            kw, rest = m.group(1), m.group(2).strip()
            if kw == "if":
                val = _eval_condition_expr(rest, env)
                stack.append([val != _FALSE, val == _TRUE])
            elif kw == "elseif" and stack:
                if stack[-1][1]:
                    stack[-1][0] = False
                else:
                    val = _eval_condition_expr(rest, env)
                    stack[-1][0] = val != _FALSE
                    stack[-1][1] = val == _TRUE
            elif kw == "else" and stack:
                stack[-1][0] = not stack[-1][1]
                stack[-1][1] = True
            elif kw == "endif" and stack:
                stack.pop()
            result.append(False)
        else:
            result.append(all(frame[0] for frame in stack))
    return result


def debug_only_lines(code: str) -> list[bool]:
    """Return per-line booleans: True iff compiled when `DEBUG` is true and excluded in Release."""
    in_release = reachable_lines(code, {"DEBUG": _FALSE})
    in_debug = reachable_lines(code, {"DEBUG": _TRUE})
    return [(not rel) and dbg for rel, dbg in zip(in_release, in_debug)]


# ---------------------------------------------------------------------------
# File discovery
# ---------------------------------------------------------------------------


def collect_swift_files(root: Path, *, want_tests: bool) -> list[Path]:
    """Return sorted repo-relative paths of production or test Swift files under Apps/ and Packages/."""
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
            is_test = any(part.endswith("Tests") or part.endswith("UITests") for part in rel.parts)
            if want_tests:
                if is_test:
                    files.append(rel)
            else:
                if not is_test and (top != "Packages" or "Sources" in rel.parts):
                    files.append(rel)
    return sorted(files)


# ---------------------------------------------------------------------------
# Rule 1: UIKit paths forbid UISplitViewController & NavigationSplitView
# ---------------------------------------------------------------------------

_NAV_SPLIT_RE = re.compile(r"\bNavigationSplitView\b")
_UI_SPLIT_RE = re.compile(r"\bUISplitViewController\b")
_UI_SPLIT_INST_OR_SUBCLASS_RE = re.compile(
    r"(?:\bUISplitViewController\s*(?:\(|\.\s*init\b)"
    r"|\bclass\s+[A-Za-z_]\w*(?:\s*<[^>{}]*>)?\s*:\s*(?:[A-Za-z_]\w*\s*\.\s*)*UISplitViewController\b)"
)


def check_no_uikit_split_view(posix_path: str, code: str) -> list[Violation]:
    # macOS-only app target never compiles for UIKit/iOS.
    if posix_path.startswith("Apps/macOS/"):
        return []

    uikit_mask = reachable_lines(code, UIKIT_COMPILATION_ENV)
    lines = code.splitlines()
    violations: list[Violation] = []
    is_legacy_bridge = posix_path in LEGACY_UISPLIT_BRIDGE_FILES

    for idx, line in enumerate(lines):
        if idx >= len(uikit_mask) or not uikit_mask[idx]:
            continue
        line_no = idx + 1
        if _NAV_SPLIT_RE.search(line):
            violations.append(
                Violation(
                    rule="no-uikit-split-view",
                    path=posix_path,
                    line=line_no,
                    message=(
                        "NavigationSplitView is forbidden on UIKit/iOS paths "
                        "(triggers iOS 27.3.1 _solveLayout 4 GB OOM layout loops)."
                    ),
                    fix=(
                        "Gate macOS-only NavigationSplitView inside #if os(macOS) / "
                        "#if canImport(AppKit) / #if !canImport(UIKit), and use "
                        "HCDuoHomeController or single-column NavigationStack on UIKit."
                    ),
                )
            )
        if not is_legacy_bridge and _UI_SPLIT_RE.search(line):
            violations.append(
                Violation(
                    rule="no-uikit-split-view",
                    path=posix_path,
                    line=line_no,
                    message=(
                        "UISplitViewController is forbidden on UIKit/iOS paths "
                        "(triggers iOS 27.3.1 _solveLayout 4 GB OOM layout loops)."
                    ),
                    fix=(
                        "Use HCDuoHomeController (floating overlay drawer + "
                        "UIArrangementViewController) or single-column NavigationStack instead."
                    ),
                )
            )

    if is_legacy_bridge:
        # Match instantiation and subclassing across line breaks while blanking non-UIKit branches.
        uikit_code = "\n".join(
            line if idx < len(uikit_mask) and uikit_mask[idx] else ""
            for idx, line in enumerate(lines)
        )
        seen_lines: set[int] = set()
        for m in _UI_SPLIT_INST_OR_SUBCLASS_RE.finditer(uikit_code):
            matched_text = m.group(0)
            if (
                matched_text.startswith("UISplitViewController")
                and matched_text.endswith("(")
                and "\n" in matched_text
                and re.search(r":\s*$", uikit_code[max(0, m.start() - 16) : m.start()])
            ):
                continue
            line_no = line_number_at(uikit_code, m.start())
            if line_no in seen_lines:
                continue
            seen_lines.add(line_no)
            violations.append(
                Violation(
                    rule="no-uikit-split-view",
                    path=posix_path,
                    line=line_no,
                    message=(
                        "UISplitViewController is forbidden on UIKit/iOS paths "
                        "(triggers iOS 27.3.1 _solveLayout 4 GB OOM layout loops)."
                    ),
                    fix=(
                        "Use HCDuoHomeController (floating overlay drawer + "
                        "UIArrangementViewController) or single-column NavigationStack instead."
                    ),
                )
            )

    return violations


# ---------------------------------------------------------------------------
# Rule 2: .fileExporter(defaultFilename:) & Transferable.suggestedFileName
# ---------------------------------------------------------------------------

_FILE_EXPORTER_RE = re.compile(r"\.\s*fileExporter\s*\(")
_TRANSFER_REP_RE = re.compile(r"(?<![A-Za-z0-9_.])\b(DataRepresentation|FileRepresentation)\s*\(")
_SANITIZER_CALL_RE = re.compile(r"^HCTransferableFilename\s*\.\s*sanitize(?:Base)?\s*\(")
_STATIC_STRING_RE = re.compile(r'^(#*)("(?:[^"\\]|\\.)*")\1$', re.S)
_UNSAFE_FILENAME_CHARS_RE = re.compile(r'[/\\:\x00-\x1f\x7f]')


def _split_top_level_args(arg_str: str) -> list[tuple[int, str]]:
    """Split a Swift call argument list at top-level commas, returning `(rel_offset, arg_text)`."""
    args: list[tuple[int, str]] = []
    start = 0
    i = 0
    n = len(arg_str)
    paren = bracket = brace = 0
    while i < n:
        ch = arg_str[i]
        # Skip string literals safely so commas/parens inside strings don't split arguments.
        if ch == "#" or ch == '"':
            hashes = 0
            j = i
            while j < n and arg_str[j] == "#":
                hashes += 1
                j += 1
            if j < n and arg_str[j] == '"':
                is_multi = j + 2 < n and arg_str[j : j + 3] == '"""'
                delim_len = 3 if is_multi else 1
                end_delim = ('"""' if is_multi else '"') + ("#" * hashes)
                i = j + delim_len
                while i < n:
                    if arg_str.startswith(end_delim, i):
                        i += len(end_delim)
                        break
                    if arg_str[i] == "\\" and i + 1 + hashes < n and arg_str[i + 1 : i + 1 + hashes] == "#" * hashes:
                        i += 2 + hashes
                        continue
                    i += 1
                continue
        if ch == "(":
            paren += 1
        elif ch == ")":
            paren = max(0, paren - 1)
        elif ch == "[":
            bracket += 1
        elif ch == "]":
            bracket = max(0, bracket - 1)
        elif ch == "{":
            brace += 1
        elif ch == "}":
            brace = max(0, brace - 1)
        elif ch == "," and paren == 0 and bracket == 0 and brace == 0:
            args.append((start, arg_str[start:i]))
            start = i + 1
        i += 1
    if start < n:
        args.append((start, arg_str[start:n]))
    return args


def _is_safe_static_filename_literal(expr: str) -> bool:
    """True when `expr` is a single non-empty, non-interpolated Swift string literal safe for NSFileWrapper."""
    s = expr.strip()
    m = _STATIC_STRING_RE.match(s)
    if not m:
        return False
    hashes, quoted = m.group(1), m.group(2)
    inner = quoted[1:-1]
    # Reject string interpolations `\#*(`.
    if ("\\" + hashes + "(") in inner:
        return False
    # Reject empty/whitespace-only, path separators, control chars, or all-dot names (`.`, `..`).
    trimmed = inner.strip()
    if not trimmed:
        return False
    if _UNSAFE_FILENAME_CHARS_RE.search(trimmed):
        return False
    if all(ch == "." for ch in trimmed):
        return False
    return True


def _is_sanitized_filename_expr(expr: str) -> bool:
    """True when `expr` is a full `HCTransferableFilename.sanitize[Base](...)` call or safe static literal."""
    s = expr.strip()
    if _is_safe_static_filename_literal(s):
        return True
    s_code = strip_comments_and_strings(s)
    m = _SANITIZER_CALL_RE.match(s_code)
    if not m:
        return False
    open_paren = m.end() - 1
    close_paren = find_matching_delim(s_code, open_paren, "(", ")")
    return close_paren == len(s_code) - 1


def _strip_outer_parens(expr: str) -> str:
    """Repeatedly strip balanced outer `(...)` wrapping the entire expression."""
    s = expr.strip()
    while len(s) >= 2 and s[0] == "(" and s[-1] == ")":
        if find_matching_delim(s, 0, "(", ")") == len(s) - 1:
            s = s[1:-1].strip()
        else:
            break
    return s


def _parse_single_string_literal(expr: str) -> tuple[bool, bool, list[str]]:
    """Parse `expr` if it is a single Swift string literal.

    Returns `(is_string_literal, has_interpolation, static_chunks)`.
    """
    s = expr.strip()
    n = len(s)
    if n < 2:
        return (False, False, [])
    hashes = 0
    while hashes < n and s[hashes] == "#":
        hashes += 1
    if hashes >= n or s[hashes] != '"':
        return (False, False, [])
    is_multiline = hashes + 2 < n and s[hashes : hashes + 3] == '"""'
    delim_len = 3 if is_multiline else 1
    end_delim = ('"""' if is_multiline else '"') + ("#" * hashes)
    i = hashes + delim_len
    chunks: list[str] = []
    cur: list[str] = []
    has_interpolation = False
    while i < n:
        if s.startswith(end_delim, i):
            end_pos = i + len(end_delim)
            if end_pos == n:
                chunks.append("".join(cur))
                return (True, has_interpolation, chunks)
            return (False, False, [])
        if s[i] == "\\" and i + 1 + hashes < n and s[i + 1 : i + 1 + hashes] == "#" * hashes:
            next_idx = i + 1 + hashes
            if s[next_idx] == "(":
                has_interpolation = True
                chunks.append("".join(cur))
                cur = []
                # Skip balanced interpolation expression `(...)`
                close_p = find_matching_delim(s, next_idx, "(", ")")
                if close_p >= n:
                    return (False, False, [])
                i = close_p + 1
                continue
            # Regular escape sequence (e.g. \n, \t, \\, \")
            esc = s[next_idx]
            if esc == "\\":
                cur.append("\\")
            elif esc in ("n", "r", "t", "0"):
                cur.append("\x00")
            else:
                cur.append(esc)
            i = next_idx + 1
            continue
        if not is_multiline and s[i] == "\n":
            return (False, False, [])
        cur.append(s[i])
        i += 1
    return (False, False, [])


def _split_top_level_ternary(expr: str) -> tuple[str, str] | None:
    """If `expr` is a top-level ternary `cond ? then_expr : else_expr`, return `(then_expr, else_expr)`."""
    code = strip_comments_and_strings(expr)
    n = len(code)
    paren = bracket = brace = 0
    q_idx = -1
    q_depth = 0
    for i, ch in enumerate(code):
        if ch == "(":
            paren += 1
        elif ch == ")":
            paren = max(0, paren - 1)
        elif ch == "[":
            bracket += 1
        elif ch == "]":
            bracket = max(0, bracket - 1)
        elif ch == "{":
            brace += 1
        elif ch == "}":
            brace = max(0, brace - 1)
        elif paren == 0 and bracket == 0 and brace == 0:
            if ch == "?" and i > 0 and code[i - 1].isspace() and i + 1 < n and code[i + 1].isspace():
                if q_idx == -1:
                    q_idx = i
                q_depth += 1
            elif ch == ":" and q_idx != -1:
                q_depth -= 1
                if q_depth == 0:
                    return (expr[q_idx + 1 : i].strip(), expr[i + 1 :].strip())
    return None


def _split_top_level_nil_coalescing(expr: str) -> list[str]:
    """Split `expr` on top-level `??` outside strings, parens, brackets, and braces."""
    code = strip_comments_and_strings(expr)
    n = len(code)
    parts: list[str] = []
    start = 0
    i = 0
    paren = bracket = brace = 0
    while i < n:
        ch = code[i]
        if ch == "(":
            paren += 1
        elif ch == ")":
            paren = max(0, paren - 1)
        elif ch == "[":
            bracket += 1
        elif ch == "]":
            bracket = max(0, bracket - 1)
        elif ch == "{":
            brace += 1
        elif ch == "}":
            brace = max(0, brace - 1)
        elif paren == 0 and bracket == 0 and brace == 0 and code.startswith("??", i):
            parts.append(expr[start:i].strip())
            i += 2
            start = i
            continue
        i += 1
    parts.append(expr[start:n].strip())
    return parts


def _is_unsafe_suggested_filename_expr(expr: str) -> bool:
    """True when `expr` is `nil` or a string literal that is empty, all-dot, or contains path separators."""
    s = _strip_outer_parens(expr)
    if not s or s == "nil":
        return True
    ternary = _split_top_level_ternary(s)
    if ternary is not None:
        return _is_unsafe_suggested_filename_expr(ternary[0]) or _is_unsafe_suggested_filename_expr(ternary[1])
    coalesce_parts = _split_top_level_nil_coalescing(s)
    if len(coalesce_parts) > 1:
        return _is_unsafe_suggested_filename_expr(coalesce_parts[-1])
    is_lit, has_interp, chunks = _parse_single_string_literal(s)
    if not is_lit:
        return False
    if has_interp:
        return any(bool(_UNSAFE_FILENAME_CHARS_RE.search(chunk)) for chunk in chunks)
    trimmed = "".join(chunks).strip()
    if not trimmed:
        return True
    if _UNSAFE_FILENAME_CHARS_RE.search(trimmed):
        return True
    if all(ch == "." for ch in trimmed):
        return True
    return False


_CLOSURE_STMT_START_KW_RE = re.compile(
    r"^(?:for|if|guard|let|var|return|switch|while|repeat|do|defer|throw|break|continue)\b"
)


def _strip_closure_signature(body: str) -> str:
    """Remove an optional Swift closure signature (`[cap] params -> Ret in`) from `body`."""
    n = len(body)
    start = 0
    while start < n and body[start].isspace():
        start += 1
    if start >= n or _CLOSURE_STMT_START_KW_RE.match(body[start:]):
        return body

    i = start
    paren = bracket = angle = 0
    while i < n:
        ch = body[i]
        if ch == "(":
            paren += 1
        elif ch == ")":
            paren = max(0, paren - 1)
        elif ch == "[":
            bracket += 1
        elif ch == "]":
            bracket = max(0, bracket - 1)
        elif ch == "<" and paren == 0 and bracket == 0:
            angle += 1
        elif ch == ">" and angle > 0 and paren == 0 and bracket == 0:
            angle -= 1
        elif paren == 0 and bracket == 0 and angle == 0:
            if ch in '{};"\n':
                return body
            if ch == "#" and i + 1 < n and body[i + 1] in '"#':
                return body
            if body.startswith("in", i):
                prev_ok = i == start or not (body[i - 1].isalnum() or body[i - 1] == "_")
                next_ok = i + 2 == n or not (body[i + 2].isalnum() or body[i + 2] == "_")
                if prev_ok and next_ok:
                    return body[i + 2 :]
        i += 1
    return body


def _closure_returns_unsafe_suggested_filename(body_no_comments: str) -> bool:
    """True when a `.suggestedFileName { ... }` closure directly returns nil or an unsafe literal."""
    body = _strip_closure_signature(body_no_comments)
    stripped = body.strip()
    if not stripped:
        return True
    if _is_unsafe_suggested_filename_expr(stripped):
        return True

    # Scan explicit `return <expr>` statements inside this closure (including control-flow blocks,
    # but skipping nested non-control-flow closures).
    body_code = strip_comments_and_strings(body)
    n = len(body)
    i = 0
    brace_is_control: list[bool] = []
    while i < n:
        ch = body_code[i]
        if ch == "{":
            header = _statement_header_before_brace(body_code, i)
            brace_is_control.append(bool(_CONTROL_HEADER_RE.search(header)))
            i += 1
            continue
        if ch == "}":
            if brace_is_control:
                brace_is_control.pop()
            i += 1
            continue
        if all(brace_is_control) and body_code.startswith("return", i):
            prev_ok = i == 0 or not (body_code[i - 1].isalnum() or body_code[i - 1] in "_.")
            next_ok = i + 6 == n or not (body_code[i + 6].isalnum() or body_code[i + 6] == "_")
            if prev_ok and next_ok:
                j = i + 6
                paren = bracket = brace = 0
                while j < n:
                    c = body_code[j]
                    if c == "(":
                        paren += 1
                    elif c == ")":
                        if paren == 0:
                            break
                        paren -= 1
                    elif c == "[":
                        bracket += 1
                    elif c == "]":
                        if bracket == 0:
                            break
                        bracket -= 1
                    elif c == "{":
                        brace += 1
                    elif c == "}":
                        if brace == 0:
                            break
                        brace -= 1
                    elif paren == 0 and bracket == 0 and brace == 0 and c in ";\n":
                        break
                    j += 1
                ret_expr = body[i + 6 : j].strip()
                if ret_expr and _is_unsafe_suggested_filename_expr(ret_expr):
                    return True
                i = j
                continue
        i += 1
    return False


def _scan_chained_modifiers(
    code: str, start_idx: int
) -> list[tuple[str, int, int, list[tuple[int, int]]]]:
    """Walk trailing closures and chained `.member` calls after a Swift expression.

    Returns `[(member_name, open_paren_or_-1, close_paren_or_-1, [(closure_open, closure_close), ...])]`.
    """
    n = len(code)
    i = start_idx
    modifiers: list[tuple[str, int, int, list[tuple[int, int]]]] = []

    def skip_ws() -> None:
        nonlocal i
        while i < n and code[i].isspace():
            i += 1

    while i < n:
        skip_ws()
        if i >= n:
            break
        # Unlabeled trailing closure `{ ... }`
        if code[i] == "{":
            close_b = find_matching_delim(code, i, "{", "}")
            i = close_b + 1
            continue
        # Labeled trailing closure `label: { ... }`
        lm = re.match(r"[A-Za-z_]\w*\s*:\s*\{", code[i:])
        if lm:
            brace_idx = i + lm.end() - 1
            close_b = find_matching_delim(code, brace_idx, "{", "}")
            i = close_b + 1
            continue
        # Chained modifier `.name(...) { ... }`
        if code[i] == ".":
            mm = re.match(r"\.\s*([A-Za-z_]\w*)", code[i:])
            if not mm:
                break
            member_name = mm.group(1)
            i += mm.end()
            skip_ws()
            open_p = close_p = -1
            if i < n and code[i] == "(":
                open_p = i
                close_p = find_matching_delim(code, i, "(", ")")
                i = close_p + 1
                skip_ws()
            trailing_closures: list[tuple[int, int]] = []
            # Consume trailing closure(s) attached to this modifier
            while i < n:
                skip_ws()
                if i < n and code[i] == "{":
                    close_b = find_matching_delim(code, i, "{", "}")
                    trailing_closures.append((i, close_b))
                    i = close_b + 1
                else:
                    lm2 = re.match(r"[A-Za-z_]\w*\s*:\s*\{", code[i:])
                    if lm2:
                        brace_idx = i + lm2.end() - 1
                        close_b = find_matching_delim(code, brace_idx, "{", "}")
                        trailing_closures.append((brace_idx, close_b))
                        i = close_b + 1
                    else:
                        break
            modifiers.append((member_name, open_p, close_p, trailing_closures))
            continue
        break

    return modifiers


def check_transferable_filename_sanitization(
    posix_path: str,
    code: str,
    no_comments: str,
) -> list[Violation]:
    violations: list[Violation] = []

    # 2a. `.fileExporter(... defaultFilename: ...)`
    for m in _FILE_EXPORTER_RE.finditer(code):
        open_p = m.end() - 1
        close_p = find_matching_delim(code, open_p, "(", ")")
        # Use `no_comments` slice with identical indices to inspect string literals accurately.
        arg_str = no_comments[open_p + 1 : close_p]
        for rel_off, raw_arg in _split_top_level_args(arg_str):
            am = re.match(r"^(\s*)defaultFilename\s*:\s*(.*)$", raw_arg, re.S)
            if not am:
                continue
            expr = am.group(2).strip()
            if not _is_sanitized_filename_expr(expr):
                line_no = line_number_at(code, open_p + 1 + rel_off + len(am.group(1)))
                violations.append(
                    Violation(
                        rule="transferable-filename-sanitization",
                        path=posix_path,
                        line=line_no,
                        message=(
                            ".fileExporter(defaultFilename:) must pass "
                            "HCTransferableFilename.sanitize(...) or a safe non-empty static literal "
                            "(prevents iOS 27.3 NSFileWrapper SIGABRT)."
                        ),
                        fix=(
                            'Wrap the argument in HCTransferableFilename.sanitize(value, fallback: "file") '
                            "or use a safe non-empty static filename literal."
                        ),
                    )
                )

    # 2b. `DataRepresentation` / `FileRepresentation` must chain `.suggestedFileName`
    for m in _TRANSFER_REP_RE.finditer(code):
        kind = m.group(1)
        open_p = m.end() - 1
        close_p = find_matching_delim(code, open_p, "(", ")")
        init_args = code[open_p + 1 : close_p]
        # Import-only representations never export files via NSFileWrapper.
        if (
            re.search(r"\bimportedContentType\s*:", init_args)
            and not re.search(r"\b(?:exportedContentType|contentType)\s*:", init_args)
        ):
            continue

        modifiers = _scan_chained_modifiers(code, close_p + 1)
        suggested_mods = [mod for mod in modifiers if mod[0] == "suggestedFileName"]
        if not suggested_mods:
            line_no = line_number_at(code, m.start())
            violations.append(
                Violation(
                    rule="transferable-filename-sanitization",
                    path=posix_path,
                    line=line_no,
                    message=(
                        f"{kind} must chain .suggestedFileName {{ ... }} "
                        "(omitting suggestedFileName triggers iOS 27.3 NSFileWrapper SIGABRT)."
                    ),
                    fix=(
                        "Chain .suggestedFileName { HCTransferableFilename.sanitize(...) } "
                        f"(or a sanitized filename property) on this {kind}."
                    ),
                )
            )
        else:
            for _, mod_open, mod_close, trailing_closures in suggested_mods:
                reported = False
                if mod_open != -1 and mod_close != -1:
                    raw_expr = no_comments[mod_open + 1 : mod_close].strip()
                    if raw_expr.startswith("{") and raw_expr.endswith("}"):
                        unsafe = _closure_returns_unsafe_suggested_filename(raw_expr[1:-1])
                    else:
                        unsafe = _is_unsafe_suggested_filename_expr(raw_expr)
                    if unsafe:
                        reported = True
                        line_no = line_number_at(code, mod_open)
                        violations.append(
                            Violation(
                                rule="transferable-filename-sanitization",
                                path=posix_path,
                                line=line_no,
                                message=(
                                    f"{kind}.suggestedFileName must not return nil or an unsafe/empty/all-dot/separator literal "
                                    "(triggers iOS 27.3 NSFileWrapper SIGABRT)."
                                ),
                                fix='Pass HCTransferableFilename.sanitize(...) or a safe non-empty filename.',
                            )
                        )
                if not reported:
                    for c_open, c_close in trailing_closures:
                        body_no_comments = no_comments[c_open + 1 : c_close]
                        if _closure_returns_unsafe_suggested_filename(body_no_comments):
                            line_no = line_number_at(code, c_open)
                            violations.append(
                                Violation(
                                    rule="transferable-filename-sanitization",
                                    path=posix_path,
                                    line=line_no,
                                    message=(
                                        f"{kind}.suggestedFileName closure must not return nil or an unsafe/empty/all-dot/separator literal "
                                        "(triggers iOS 27.3 NSFileWrapper SIGABRT)."
                                    ),
                                    fix='Return HCTransferableFilename.sanitize(...) or a safe non-empty filename.',
                                )
                            )
                            break

    return violations


# ---------------------------------------------------------------------------
# Rule 3: Forbid `#available(` / `#unavailable(` inside `@ToolbarContentBuilder`
# ---------------------------------------------------------------------------

_TOOLBAR_BUILDER_RE = re.compile(r"@ToolbarContentBuilder\b")
_AVAILABILITY_CHECK_RE = re.compile(r"#(?:available|unavailable)\s*\(")


def _paren_depth_at(code: str, pos: int) -> int:
    depth = 0
    for i in range(pos):
        ch = code[i]
        if ch == "(":
            depth += 1
        elif ch == ")":
            depth = max(0, depth - 1)
    return depth


_NEXT_DECL_START_RE = re.compile(
    r"^\s*(?:@[A-Za-z_]\w*(?:\([^)]*\))?\s+)*"
    r"(?:(?:public|package|internal|private|fileprivate|open|static|class|final|override|mutating|nonmutating)\s+)*"
    r"(?:func|var|let|init|subscript|struct|class|enum|actor|protocol|extension|typealias|associatedtype)\b"
)


def _find_decl_body_open_brace(code: str, start_idx: int) -> int:
    """From right after `@ToolbarContentBuilder`, locate the opening `{` of its declaration body."""
    i = start_idx
    n = len(code)
    paren = bracket = angle = 0
    seen_decl_kw = False
    while i < n:
        ch = code[i]
        if ch == "(":
            paren += 1
        elif ch == ")":
            paren = max(0, paren - 1)
        elif ch == "[":
            bracket += 1
        elif ch == "]":
            bracket = max(0, bracket - 1)
        elif ch == "<" and paren == 0 and bracket == 0:
            angle += 1
        elif ch == ">" and angle > 0 and paren == 0 and bracket == 0:
            angle -= 1
        elif paren == 0 and bracket == 0 and angle == 0:
            if ch == "{":
                return i
            if ch in ";}":
                return -1
            if not seen_decl_kw and re.match(r"\b(?:func|var)\b", code[i:]):
                seen_decl_kw = True
            elif seen_decl_kw and ch == "\n":
                next_line_end = code.find("\n", i + 1)
                next_line = code[i + 1 : next_line_end if next_line_end != -1 else n]
                if _NEXT_DECL_START_RE.match(next_line):
                    return -1
        i += 1
    return -1


def check_no_available_in_toolbar_builder(posix_path: str, code: str) -> list[Violation]:
    violations: list[Violation] = []
    for m in _TOOLBAR_BUILDER_RE.finditer(code):
        # Ignore parameter attributes like `func hcToolbar(@ToolbarContentBuilder content: () -> Content)`.
        if _paren_depth_at(code, m.start()) > 0:
            continue
        open_brace = _find_decl_body_open_brace(code, m.end())
        if open_brace == -1:
            continue
        close_brace = find_matching_delim(code, open_brace, "{", "}")
        body = code[open_brace : close_brace + 1]
        decl_line = line_number_at(code, m.start())
        for av in _AVAILABILITY_CHECK_RE.finditer(body):
            av_line = line_number_at(code, open_brace + av.start())
            violations.append(
                Violation(
                    rule="no-available-in-toolbar-builder",
                    path=posix_path,
                    line=av_line,
                    message=(
                        f"{av.group(0).rstrip('(').strip()}(...) inside @ToolbarContentBuilder "
                        f"(declared at line {decl_line}) is forbidden "
                        "(triggers Release -O missing buildLimitedAvailability link failure)."
                    ),
                    fix=(
                        "Hoist #available(...) out to a @ViewBuilder wrapper or .hcToolbar, "
                        "and split into separate @available(...) @ToolbarContentBuilder declarations."
                    ),
                )
            )
    return violations


# ---------------------------------------------------------------------------
# Rule 4: UNUserNotificationCenter.current() requires availability guard
# ---------------------------------------------------------------------------

_UN_CURRENT_RE = re.compile(r"\bUNUserNotificationCenter\s*\.\s*current\s*\(\s*\)")
_AVAIL_CALL_STR = r"UserNotificationCenterAvailability\s*\.\s*isAvailable\s*\([^)]*\)"
_AVAIL_CALL_EXACT_RE = re.compile(rf"^{_AVAIL_CALL_STR}$", re.S)
_AVAIL_EQ_TRUE_RE = re.compile(
    rf"^(?:{_AVAIL_CALL_STR}\s*(?:==\s*true|!=\s*false)|(?:true\s*==|false\s*!=)\s*{_AVAIL_CALL_STR})$",
    re.S,
)
_AVAIL_EQ_FALSE_RE = re.compile(
    rf"^(?:{_AVAIL_CALL_STR}\s*(?:==\s*false|!=\s*true)|(?:false\s*==|true\s*!=)\s*{_AVAIL_CALL_STR})$",
    re.S,
)
_SCOPE_BOUNDARY_RE = re.compile(
    r"\b(?:func|init|deinit|subscript|struct|class|enum|actor|extension|protocol)\b"
)
_CONTROL_HEADER_RE = re.compile(r"\b(?:if|else|for|while|repeat|do|catch|switch|guard|defer)\b")
_MAX_COND_TRUTH_TABLE_ATOMS = 8


def _statement_header_before_brace(code: str, brace_open: int) -> str:
    """Return the header text leading into `{` at `brace_open` without crossing prior scopes."""
    start = brace_open
    paren = bracket = 0
    while start > 0:
        ch = code[start - 1]
        if ch == ")":
            paren += 1
        elif ch == "(":
            if paren == 0:
                break
            paren -= 1
        elif ch == "]":
            bracket += 1
        elif ch == "[":
            if bracket == 0:
                break
            bracket -= 1
        elif paren == 0 and bracket == 0 and ch in "{};":
            break
        start -= 1
    return code[start:brace_open]


def _mask_nested_braces(snippet: str) -> str:
    """Replace all `{ ... }` blocks inside `snippet` with spaces (keeping top-level statements)."""
    out = list(snippet)
    depth = 0
    for i, ch in enumerate(snippet):
        if ch == "{":
            depth += 1
            out[i] = " "
        elif ch == "}":
            if depth > 0:
                depth -= 1
            out[i] = " "
        elif depth > 0 and ch != "\n":
            out[i] = " "
    return "".join(out)


def _split_top_level_op(expr: str, op: str) -> list[str]:
    """Split `expr` on `op` (`','`, `'&&'`, or `'||'`) outside `(...)`, `[...]`, `{...}`."""
    parts: list[str] = []
    start = 0
    i = 0
    n = len(expr)
    op_len = len(op)
    paren = bracket = brace = 0
    while i < n:
        ch = expr[i]
        if ch == "(":
            paren += 1
        elif ch == ")":
            paren = max(0, paren - 1)
        elif ch == "[":
            bracket += 1
        elif ch == "]":
            bracket = max(0, bracket - 1)
        elif ch == "{":
            brace += 1
        elif ch == "}":
            brace = max(0, brace - 1)
        elif paren == 0 and bracket == 0 and brace == 0 and expr.startswith(op, i):
            parts.append(expr[start:i])
            i += op_len
            start = i
            continue
        i += 1
    parts.append(expr[start:n])
    return parts


def _has_top_level_colon(expr: str) -> bool:
    """True when `:` appears outside `(...)`, `[...]`, `{...}` (e.g., ternary `a ? b : c`)."""
    paren = bracket = brace = 0
    for ch in expr:
        if ch == "(":
            paren += 1
        elif ch == ")":
            paren = max(0, paren - 1)
        elif ch == "[":
            bracket += 1
        elif ch == "]":
            bracket = max(0, bracket - 1)
        elif ch == "{":
            brace += 1
        elif ch == "}":
            brace = max(0, brace - 1)
        elif paren == 0 and bracket == 0 and brace == 0 and ch == ":":
            return True
    return False


def _clause_guarantees_available(clause: str) -> bool:
    """True when `clause` evaluating to true provably implies `isAvailable() == true`."""
    s = _strip_outer_parens(clause)
    if not s or _has_top_level_colon(s):
        return False
    or_parts = _split_top_level_op(s, "||")
    if len(or_parts) > 1:
        return all(_clause_guarantees_available(p) for p in or_parts)
    and_parts = _split_top_level_op(s, "&&")
    if len(and_parts) > 1:
        return any(_clause_guarantees_available(p) for p in and_parts)
    if s.startswith("!"):
        return _clause_guarantees_true_when_unavailable(s[1:])
    return bool(_AVAIL_CALL_EXACT_RE.match(s) or _AVAIL_EQ_TRUE_RE.match(s))


def _clause_guarantees_true_when_unavailable(clause: str) -> bool:
    """True when `isAvailable() == false` provably forces `clause` to evaluate to true."""
    s = _strip_outer_parens(clause)
    if not s or _has_top_level_colon(s):
        return False
    or_parts = _split_top_level_op(s, "||")
    if len(or_parts) > 1:
        return any(_clause_guarantees_true_when_unavailable(p) for p in or_parts)
    and_parts = _split_top_level_op(s, "&&")
    if len(and_parts) > 1:
        return all(_clause_guarantees_true_when_unavailable(p) for p in and_parts)
    if s.startswith("!"):
        return _clause_guarantees_available(s[1:])
    return bool(_AVAIL_EQ_FALSE_RE.match(s))


def _expr_guarantees_available(cond: str) -> bool:
    """True when a Swift `if`/`guard` condition list succeeding proves `isAvailable() == true`."""
    clauses = _split_top_level_op(cond, ",")
    return any(_clause_guarantees_available(c) for c in clauses)


def _expr_guarantees_true_when_unavailable(cond: str) -> bool:
    """True when a Swift `if` condition list is guaranteed to succeed whenever `isAvailable() == false`."""
    clauses = _split_top_level_op(cond, ",")
    return bool(clauses) and all(_clause_guarantees_true_when_unavailable(c) for c in clauses)


def _last_top_level_if_condition(header: str) -> str | None:
    """Return the condition text after the last top-level `if` keyword in `header`, or None."""
    n = len(header)
    paren = bracket = brace = 0
    last_end = -1
    i = 0
    while i < n:
        ch = header[i]
        if ch == "(":
            paren += 1
        elif ch == ")":
            paren = max(0, paren - 1)
        elif ch == "[":
            bracket += 1
        elif ch == "]":
            bracket = max(0, bracket - 1)
        elif ch == "{":
            brace += 1
        elif ch == "}":
            brace = max(0, brace - 1)
        elif paren == 0 and bracket == 0 and brace == 0 and header.startswith("if", i):
            prev_ok = i == 0 or not (header[i - 1].isalnum() or header[i - 1] in "_.")
            next_ok = i + 2 == n or not (header[i + 2].isalnum() or header[i + 2] == "_")
            if prev_ok and next_ok:
                last_end = i + 2
                i += 2
                continue
        i += 1
    if last_end == -1:
        return None
    return header[last_end:]


def _scan_guard_else_open(snippet: str, after_guard: int) -> tuple[int, int] | None:
    """From right after `guard`, return `(else_kw_start, else_open_brace)` at depth 0, or None."""
    n = len(snippet)
    i = after_guard
    paren = bracket = brace = 0
    while i < n:
        ch = snippet[i]
        if ch == "(":
            paren += 1
        elif ch == ")":
            paren = max(0, paren - 1)
        elif ch == "[":
            bracket += 1
        elif ch == "]":
            bracket = max(0, bracket - 1)
        elif ch == "{":
            if paren == 0 and bracket == 0 and brace == 0:
                return None
            brace += 1
        elif ch == "}":
            if paren == 0 and bracket == 0 and brace == 0:
                return None
            brace -= 1
        elif paren == 0 and bracket == 0 and brace == 0:
            if ch == ";":
                return None
            if snippet.startswith("else", i):
                prev_ok = i == after_guard or not (snippet[i - 1].isalnum() or snippet[i - 1] == "_")
                next_ok = i + 4 == n or not (snippet[i + 4].isalnum() or snippet[i + 4] == "_")
                if prev_ok and next_ok:
                    j = i + 4
                    while j < n and snippet[j].isspace():
                        j += 1
                    if j < n and snippet[j] == "{":
                        return (i, j)
        i += 1
    return None


def _scan_if_open_brace(snippet: str, after_if: int) -> int:
    """From right after `if`, return index of its opening `{` at depth 0, or -1."""
    n = len(snippet)
    i = after_if
    paren = bracket = 0
    while i < n:
        ch = snippet[i]
        if ch == "(":
            paren += 1
        elif ch == ")":
            paren = max(0, paren - 1)
        elif ch == "[":
            bracket += 1
        elif ch == "]":
            bracket = max(0, bracket - 1)
        elif paren == 0 and bracket == 0:
            if ch == "{":
                return i
            if ch in ";}":
                return -1
        i += 1
    return -1


def _guards_cover_all_compilation_paths(
    directives: list[_CondDirective],
    call_line: int,
    guards: list[tuple[frozenset[int], ...]],
) -> bool:
    """True iff every compilation path reaching `call_line` also compiles at least one complete guard."""
    if not guards:
        return False
    if not directives:
        return True

    all_lines_set: set[int] = {call_line}
    for req_groups in guards:
        for grp in req_groups:
            all_lines_set.update(grp)
    query_lines = sorted(all_lines_set)
    scope_atoms = sorted(_collect_scope_cond_atoms(directives, query_lines[0], query_lines[-1]))

    if len(scope_atoms) <= _MAX_COND_TRUTH_TABLE_ATOMS:
        # Exhaustively verify every boolean assignment of `#if` atoms in scope.
        for mask in range(1 << len(scope_atoms)):
            env = {atom: (_TRUE if (mask >> bit) & 1 else _FALSE) for bit, atom in enumerate(scope_atoms)}
            reach = _eval_lines_reachability(directives, env, query_lines)
            if not reach.get(call_line, False):
                continue
            covered = any(
                all(any(reach.get(ln, False) for ln in grp) for grp in req_groups)
                for req_groups in guards
            )
            if not covered:
                return False
        return True

    # Conservative structural fallback for scopes with unusually many distinct `#if` atoms:
    # require a single guard whose every required line sits in the same or an enclosing `#if` branch.
    stacks = _branch_stacks_for_lines(directives, query_lines)
    call_stack = stacks[call_line]
    for req_groups in guards:
        if all(
            any(call_stack[: len(stacks[ln])] == stacks[ln] for ln in grp)
            for grp in req_groups
        ):
            return True
    return False


def _has_dominating_un_availability_guard(
    code: str,
    call_pos: int,
    directives: list[_CondDirective],
) -> bool:
    enclosing = enclosing_brace_positions(code, call_pos)
    guards: list[tuple[frozenset[int], ...]] = []

    for brace_open in enclosing:
        header = _statement_header_before_brace(code, brace_open)

        # Case 1: Enclosed directly by `if ... UserNotificationCenterAvailability.isAvailable() { ... }`
        # (and not inside an `else` branch).
        if not re.search(r"\belse\s*$", header.rstrip()):
            if_cond = _last_top_level_if_condition(header)
            if if_cond is not None and _expr_guarantees_available(if_cond):
                guards.append((frozenset({line_number_at(code, brace_open) - 1}),))

        # Case 2: Preceding top-level `guard UserNotificationCenterAvailability.isAvailable() else { ... }`
        # or early-exit `if !UserNotificationCenterAvailability.isAvailable() { return/throw }` in this block.
        prefix = code[brace_open + 1 : call_pos]
        masked = _mask_nested_braces(prefix)

        for gm in re.finditer(r"\bguard\b", masked):
            res = _scan_guard_else_open(prefix, gm.end())
            if res is None:
                continue
            else_kw_start, else_open = res
            else_close = find_matching_delim(prefix, else_open, "{", "}")
            if else_close >= len(prefix):
                continue
            cond = prefix[gm.end() : else_kw_start]
            if _expr_guarantees_available(cond):
                guard_line = line_number_at(code, brace_open + 1 + gm.start()) - 1
                guards.append((frozenset({guard_line}),))

        for em in re.finditer(r"\bif\b", masked):
            # Reject `else if ... { return }`: if the preceding `if` ran, this check was skipped.
            if re.search(r"\belse\s*$", masked[: em.start()]):
                continue
            if_open = _scan_if_open_brace(prefix, em.end())
            if if_open == -1:
                continue
            if_close = find_matching_delim(prefix, if_open, "{", "}")
            if if_close >= len(prefix):
                continue
            cond = prefix[em.end() : if_open]
            if not _expr_guarantees_true_when_unavailable(cond):
                continue
            body = prefix[if_open + 1 : if_close]
            masked_body = _mask_nested_braces(body)
            exit_lines = {
                line_number_at(code, brace_open + 1 + if_open + 1 + ex.start()) - 1
                for ex in re.finditer(r"\b(?:return|throw)\b", masked_body)
            }
            if exit_lines:
                if_line = line_number_at(code, brace_open + 1 + em.start()) - 1
                guards.append((frozenset({if_line}), frozenset(exit_lines)))

        # Stop climbing once we exit a function / initializer / computed property / type body.
        if _SCOPE_BOUNDARY_RE.search(header):
            break
        if re.search(r"\b(?:var|let)\b", header) and "=" not in header and not _CONTROL_HEADER_RE.search(header):
            break

    call_line = line_number_at(code, call_pos) - 1
    return _guards_cover_all_compilation_paths(directives, call_line, guards)


def check_guard_unuser_notification_center(posix_path: str, code: str) -> list[Violation]:
    if posix_path in UN_AVAILABILITY_ALLOWLIST_FILES:
        return []

    matches = list(_UN_CURRENT_RE.finditer(code))
    if not matches:
        return []

    directives = _parse_cond_directives(code)
    violations: list[Violation] = []
    for m in matches:
        if not _has_dominating_un_availability_guard(code, m.start(), directives):
            line_no = line_number_at(code, m.start())
            violations.append(
                Violation(
                    rule="guard-unuser-notification-center",
                    path=posix_path,
                    line=line_no,
                    message=(
                        "UNUserNotificationCenter.current() called without a dominating "
                        "UserNotificationCenterAvailability.isAvailable() guard "
                        "(throws uncatchable Obj-C NSInternalInconsistencyException in hostless xctest)."
                    ),
                    fix=(
                        "Add 'guard UserNotificationCenterAvailability.isAvailable() else { return }' "
                        "(or wrap in 'if UserNotificationCenterAvailability.isAvailable() { ... }') "
                        "before calling UNUserNotificationCenter.current()."
                    ),
                )
            )
    return violations


# ---------------------------------------------------------------------------
# Rule 5: Static scan for `#if DEBUG` symbols referenced unguarded by `Tests/`
# ---------------------------------------------------------------------------

_ATTR_PREFIX = r"(?:@[A-Za-z_]\w*(?:\([^)]*\))?\s+)*"
_MODIFIER_PREFIX = (
    r"(?:(?:public|package|internal|open|final|indirect|static|class|override|mutating|"
    r"nonmutating|async|weak|unowned|lazy|convenience|required|private|fileprivate|"
    r"nonisolated(?:\s*\([^)]*\))?|"
    r"(?:private|fileprivate|internal|package)\s*\(\s*set\s*\))\s+)*"
)
_DECL_LINE_RE = re.compile(
    rf"^\s*{_ATTR_PREFIX}{_MODIFIER_PREFIX}"
    r"(?P<kind>struct|class|enum|actor|protocol|typealias|func|var|let)\s+"
    r"(?P<name>[A-Za-z_]\w*)"
)
_EXT_LINE_RE = re.compile(
    rf"^\s*{_ATTR_PREFIX}{_MODIFIER_PREFIX}"
    r"extension\s+(?:[A-Za-z_]\w*\s*\.\s*)*(?P<name>[A-Za-z_]\w*)"
)
_ENUM_CASE_LINE_RE = re.compile(r"^\s*(?:indirect\s+)?case\s+(?P<rest>.+)$")
_TRUE_PRIVATE_RE = re.compile(r"\b(?:private|fileprivate)\b(?!\s*\(\s*set\s*\))")
_IDENT_RE = re.compile(r"\b([A-Za-z_]\w*)\b")
_MEMBER_ACCESS_RE = re.compile(r"\.\s*([A-Za-z_]\w*)\b")


@dataclass(frozen=True)
class _DeclRecord:
    name: str
    kind: str
    path: str
    line: int
    is_debug: bool
    enclosing_type: str | None
    enclosing_is_debug_type: bool


def _extract_source_decls(posix_path: str, code: str, dbg_mask: list[bool]) -> list[_DeclRecord]:
    """Extract top-level and type/extension-member non-private declarations (ignoring func locals)."""
    lines = code.splitlines()
    # scope_stack entries: (kind_tag, type_name, is_private, is_debug_type, is_enum)
    # kind_tag is "type" or "other"
    scope_stack: list[tuple[str, str | None, bool, bool, bool]] = []
    pending_type: tuple[str, bool, bool, bool] | None = None
    decls: list[_DeclRecord] = []

    for idx, line in enumerate(lines):
        if _SKIP_DIRECTIVE_RE.match(line):
            continue
        in_type_or_top = all(entry[0] == "type" for entry in scope_stack)
        if in_type_or_top:
            enclosing_priv = any(entry[2] for entry in scope_stack)
            enclosing_dbg_type = any(entry[3] for entry in scope_stack)
            enclosing_name = scope_stack[-1][1] if scope_stack else None
            in_enum = bool(scope_stack and scope_stack[-1][4])
            is_dbg = idx < len(dbg_mask) and dbg_mask[idx]

            dm = _DECL_LINE_RE.match(line)
            if dm:
                prefix = line[: dm.start("kind")]
                is_priv = bool(_TRUE_PRIVATE_RE.search(prefix)) or enclosing_priv
                kind = dm.group("kind")
                name = dm.group("name")
                if not is_priv:
                    decls.append(
                        _DeclRecord(
                            name=name,
                            kind=kind,
                            path=posix_path,
                            line=idx + 1,
                            is_debug=is_dbg,
                            enclosing_type=enclosing_name,
                            enclosing_is_debug_type=enclosing_dbg_type,
                        )
                    )
                if kind in ("struct", "class", "enum", "actor", "protocol"):
                    pending_type = (name, is_priv, is_dbg or enclosing_dbg_type, kind == "enum")
            else:
                em = _EXT_LINE_RE.match(line)
                if em:
                    prefix = line[: em.start("name")]
                    is_priv = bool(_TRUE_PRIVATE_RE.search(prefix)) or enclosing_priv
                    pending_type = (em.group("name"), is_priv, False, False)
                elif in_enum and not enclosing_priv:
                    cm = _ENUM_CASE_LINE_RE.match(line)
                    if cm:
                        # Extract enum case identifiers (e.g., `case alpha, beta(Int)`).
                        rest = cm.group("rest")
                        # Strip associated-value parens and raw-value assignments before splitting commas.
                        cleaned_parts = []
                        pdepth = 0
                        skip_val = False
                        for ch in rest:
                            if ch == "(":
                                pdepth += 1
                            elif ch == ")":
                                pdepth = max(0, pdepth - 1)
                            elif pdepth == 0:
                                if ch == "=":
                                    skip_val = True
                                elif ch == ",":
                                    skip_val = False
                                    cleaned_parts.append(",")
                                elif not skip_val:
                                    cleaned_parts.append(ch)
                        for part in "".join(cleaned_parts).split(","):
                            nm = re.match(r"^\s*([A-Za-z_]\w*)\b", part)
                            if nm:
                                decls.append(
                                    _DeclRecord(
                                        name=nm.group(1),
                                        kind="case",
                                        path=posix_path,
                                        line=idx + 1,
                                        is_debug=is_dbg,
                                        enclosing_type=enclosing_name,
                                        enclosing_is_debug_type=enclosing_dbg_type,
                                    )
                                )

        for ch in line:
            if ch == "{":
                if pending_type is not None:
                    scope_stack.append(
                        ("type", pending_type[0], pending_type[1], pending_type[2], pending_type[3])
                    )
                    pending_type = None
                else:
                    scope_stack.append(("other", None, False, False, False))
            elif ch == "}":
                if scope_stack:
                    scope_stack.pop()
                pending_type = None

    return decls


def check_tests_debug_symbol_guard(root: Path) -> list[Violation]:
    # 1. Collect declarations from all production Swift files.
    all_decls: list[_DeclRecord] = []
    for rel in collect_swift_files(root, want_tests=False):
        raw = (root / rel).read_text(encoding="utf-8", errors="replace")
        code = strip_comments_and_strings(raw)
        dbg_mask = debug_only_lines(code)
        all_decls.extend(_extract_source_decls(rel.as_posix(), code, dbg_mask))

    # 2. Partition into DEBUG-only vs Release symbols.
    dbg_top: dict[str, list[_DeclRecord]] = {}
    rel_top: set[str] = set()
    dbg_members: dict[tuple[str, str], list[_DeclRecord]] = {}
    rel_members: set[tuple[str, str]] = set()
    rel_all_member_names: set[str] = set()

    # First identify top-level DEBUG-only types so extensions of them are also understood.
    for rec in all_decls:
        if rec.enclosing_type is None:
            if rec.is_debug:
                dbg_top.setdefault(rec.name, []).append(rec)
            else:
                rel_top.add(rec.name)

    unique_top_dbg = {name: recs for name, recs in dbg_top.items() if name not in rel_top}

    for rec in all_decls:
        if rec.enclosing_type is None:
            continue
        key = (rec.enclosing_type, rec.name)
        if rec.is_debug:
            if not rec.enclosing_is_debug_type:
                dbg_members.setdefault(key, []).append(rec)
        else:
            rel_members.add(key)
            rel_all_member_names.add(rec.name)

    # DEBUG-only members on types that exist in Release (or extensions of DEBUG-only types).
    dbg_only_members = {k: v for k, v in dbg_members.items() if k not in rel_members}

    # Member names that NEVER appear on any Release type anywhere -> safe to flag `.name` unqualified.
    unique_member_names: dict[str, list[_DeclRecord]] = {}
    for (_, mname), recs in dbg_only_members.items():
        if mname not in rel_all_member_names:
            unique_member_names.setdefault(mname, []).extend(recs)

    # Precompile qualified `EnclosingType.memberName` patterns for non-unique member names.
    qualified_patterns: list[tuple[str, str, re.Pattern[str], _DeclRecord]] = []
    for (enc, mname), recs in sorted(dbg_only_members.items()):
        if mname in unique_member_names:
            continue
        pat = re.compile(rf"\b{re.escape(enc)}\s*\.\s*{re.escape(mname)}\b")
        qualified_patterns.append((enc, mname, pat, recs[0]))

    if not unique_top_dbg and not unique_member_names and not qualified_patterns:
        return []

    # 3. Scan all test Swift files for unguarded references.
    violations: list[Violation] = []
    for rel in collect_swift_files(root, want_tests=True):
        posix_path = rel.as_posix()
        raw = (root / rel).read_text(encoding="utf-8", errors="replace")
        code = strip_comments_and_strings(raw)
        dbg_mask = debug_only_lines(code)
        lines = code.splitlines()

        # Track non-DEBUG local declarations inside this test file so test-local helpers
        # that happen to share a symbol name do not false-positive.
        test_decls = _extract_source_decls(posix_path, code, dbg_mask)
        test_local_top = {r.name for r in test_decls if r.enclosing_type is None and not r.is_debug}
        test_local_members = {
            r.name
            for r in test_decls
            if r.enclosing_type is not None
            and not r.is_debug
            and (r.enclosing_type, r.name) not in dbg_only_members
        }

        for idx, line in enumerate(lines):
            if idx < len(dbg_mask) and dbg_mask[idx]:
                continue
            if _SKIP_DIRECTIVE_RE.match(line):
                continue
            line_no = idx + 1
            reported_on_line: set[str] = set()

            # 3a. Top-level DEBUG-only symbols
            for m in _IDENT_RE.finditer(line):
                tok = m.group(1)
                if tok in unique_top_dbg and tok not in test_local_top and tok not in reported_on_line:
                    decl = unique_top_dbg[tok][0]
                    reported_on_line.add(tok)
                    violations.append(
                        Violation(
                            rule="tests-debug-symbol-guard",
                            path=posix_path,
                            line=line_no,
                            message=(
                                f"Unguarded reference to #if DEBUG symbol '{tok}' "
                                f"(declared at {decl.path}:{decl.line})."
                            ),
                            fix=(
                                "Wrap this test or reference in '#if DEBUG ... #endif' "
                                "so Release (-O) test builds continue to compile."
                            ),
                        )
                    )

            # 3b. Unique DEBUG-only member accesses (`.member` or `\.member`)
            for m in _MEMBER_ACCESS_RE.finditer(line):
                mname = m.group(1)
                if (
                    mname in unique_member_names
                    and mname not in test_local_members
                    and mname not in reported_on_line
                ):
                    decl = unique_member_names[mname][0]
                    reported_on_line.add(mname)
                    label = f"{decl.enclosing_type}.{mname}" if decl.enclosing_type else f".{mname}"
                    violations.append(
                        Violation(
                            rule="tests-debug-symbol-guard",
                            path=posix_path,
                            line=line_no,
                            message=(
                                f"Unguarded reference to #if DEBUG member '{label}' "
                                f"(declared at {decl.path}:{decl.line})."
                            ),
                            fix=(
                                "Wrap this test or reference in '#if DEBUG ... #endif' "
                                "so Release (-O) test builds continue to compile."
                            ),
                        )
                    )

            # 3c. Type-qualified DEBUG-only member accesses (`EnclosingType.member`)
            for enc, mname, pat, decl in qualified_patterns:
                key = f"{enc}.{mname}"
                if key in reported_on_line:
                    continue
                if pat.search(line):
                    reported_on_line.add(key)
                    violations.append(
                        Violation(
                            rule="tests-debug-symbol-guard",
                            path=posix_path,
                            line=line_no,
                            message=(
                                f"Unguarded reference to #if DEBUG member '{key}' "
                                f"(declared at {decl.path}:{decl.line})."
                            ),
                            fix=(
                                "Wrap this test or reference in '#if DEBUG ... #endif' "
                                "so Release (-O) test builds continue to compile."
                            ),
                        )
                    )

    return violations


# ---------------------------------------------------------------------------
# Repository runner
# ---------------------------------------------------------------------------


def scan_repo(root: Path, rules: set[str] | None = None) -> list[Violation]:
    active = set(RULE_IDS) if rules is None else set(rules)
    violations: list[Violation] = []

    prod_rules = active & {
        "no-uikit-split-view",
        "transferable-filename-sanitization",
        "no-available-in-toolbar-builder",
        "guard-unuser-notification-center",
    }
    if prod_rules:
        for rel in collect_swift_files(root, want_tests=False):
            posix_path = rel.as_posix()
            raw = (root / rel).read_text(encoding="utf-8", errors="replace")
            code = strip_comments_and_strings(raw)

            if "no-uikit-split-view" in prod_rules:
                violations.extend(check_no_uikit_split_view(posix_path, code))
            if "transferable-filename-sanitization" in prod_rules:
                no_comments = strip_comments_only(raw)
                violations.extend(check_transferable_filename_sanitization(posix_path, code, no_comments))
            if "no-available-in-toolbar-builder" in prod_rules:
                violations.extend(check_no_available_in_toolbar_builder(posix_path, code))
            if "guard-unuser-notification-center" in prod_rules:
                violations.extend(check_guard_unuser_notification_center(posix_path, code))

    if "tests-debug-symbol-guard" in active:
        violations.extend(check_tests_debug_symbol_guard(root))

    violations.sort(key=lambda v: (v.rule, v.path, v.line))
    return violations


def check_repo(root: Path = ROOT, rules: set[str] | None = None) -> int:
    violations = scan_repo(root, rules=rules)
    if violations:
        print(
            f"ERROR: Found {len(violations)} Apple-platform / crash-safety L1 guard violation(s):",
            file=sys.stderr,
        )
        for v in violations:
            print(f"  {v.format()}", file=sys.stderr)
        return 1
    print("Apple-platform & crash-safety L1 guards passed (5/5 rules).")
    return 0


# ---------------------------------------------------------------------------
# Built-in unit tests (`--self-test`)
# ---------------------------------------------------------------------------


class AppleCrashGuardUnitTests(unittest.TestCase):
    def test_rule1_uikit_split_view(self):
        bad = "import SwiftUI\nstruct Bad: View { var body: some View { NavigationSplitView { Text(\"a\") } detail: { Text(\"b\") } } }\n"
        self.assertEqual(len(check_no_uikit_split_view("Packages/Features/Sources/Features/Bad.swift", strip_comments_and_strings(bad))), 1)

        bad_uikit = "import UIKit\nlet vc = UISplitViewController(style: .doubleColumn)\n"
        self.assertEqual(len(check_no_uikit_split_view("Apps/iOS/Sources/Bad.swift", strip_comments_and_strings(bad_uikit))), 1)

        bad_or = "#if os(iOS) || os(macOS)\nNavigationSplitView {} detail: {}\n#endif\n"
        self.assertEqual(len(check_no_uikit_split_view("Packages/Features/Sources/Features/Or.swift", strip_comments_and_strings(bad_or))), 1)

        bridge_path = "Packages/HappyClawFeatures/Sources/HappyClawFeatures/Shell/SidebarInteractiveSwipeCollapse.swift"
        bad_bridge_multiline = (
            "import UIKit\n"
            "final class BadMultilineSubclass:\n"
            "    UISplitViewController {}\n"
            "let badInit =\n"
            "    UISplitViewController\n"
            "    .init(style: .doubleColumn)\n"
            "let badCall = UISplitViewController\n"
            "    (style: .doubleColumn)\n"
        )
        self.assertEqual(
            [v.line for v in check_no_uikit_split_view(bridge_path, strip_comments_and_strings(bad_bridge_multiline))],
            [2, 5, 7],
        )
        good_bridge_types = (
            "import UIKit\n"
            "final class Bridge {\n"
            "    weak var attachedSplit: UISplitViewController?\n"
            "    var typedSplit: UISplitViewController\n"
            "    (a, b) = (1, 2)\n"
            "    #if os(macOS)\n"
            "    let macOnly = UISplitViewController\n"
            "        .init(style: .doubleColumn)\n"
            "    #endif\n"
            "}\n"
        )
        self.assertEqual(check_no_uikit_split_view(bridge_path, strip_comments_and_strings(good_bridge_types)), [])

        # Allowed macOS paths & comments/strings
        good_macos = (
            "#if os(macOS)\nNavigationSplitView {} detail: {}\n#endif\n"
            "#if canImport(AppKit)\nNavigationSplitView {} detail: {}\n#endif\n"
            "#if !canImport(UIKit)\nNavigationSplitView {} detail: {}\n#endif\n"
            "#if canImport(UIKit)\nNavigationStack {}\n#else\nNavigationSplitView {} detail: {}\n#endif\n"
            "// UISplitViewController and NavigationSplitView in comment\n"
            'let note = "NavigationSplitView UISplitViewController"\n'
            "var vis: NavigationSplitViewVisibility = .all\n"
            "var col: NavigationSplitViewColumn = .detail\n"
        )
        self.assertEqual(check_no_uikit_split_view("Packages/Features/Sources/Features/Good.swift", strip_comments_and_strings(good_macos)), [])
        self.assertEqual(check_no_uikit_split_view("Apps/macOS/Sources/App.swift", strip_comments_and_strings(bad)), [])

    def test_rule2_transferable_and_file_exporter(self):
        bad_exp = (
            "Text(\"x\").fileExporter(isPresented: $p, item: f, contentTypes: [.data], defaultFilename: rawName) { _ in }\n"
            "Text(\"y\").fileExporter(isPresented: $p, item: f, contentTypes: [.data], defaultFilename: nil) { _ in }\n"
            'Text("z").fileExporter(isPresented: $p, item: f, contentTypes: [.data], defaultFilename: "../bad") { _ in }\n'
            "struct BadT: Transferable {\n"
            "  static var transferRepresentation: some TransferRepresentation {\n"
            "    DataRepresentation(exportedContentType: .png) { _ in Data() }\n"
            "    FileRepresentation(exportedContentType: .data) { SentTransferredFile($0.url) }\n"
            '    DataRepresentation(exportedContentType: .png) { _ in Data() }.suggestedFileName { _ in "../bad" }\n'
            '    DataRepresentation(exportedContentType: .png) { _ in Data() }.suggestedFileName { _ in "" }\n'
            '    DataRepresentation(exportedContentType: .png) { _ in Data() }.suggestedFileName { _ in ".." }\n'
            '    DataRepresentation(exportedContentType: .png) { _ in Data() }.suggestedFileName { _ in nil }\n'
            '    FileRepresentation(exportedContentType: .data) { SentTransferredFile($0.url) }.suggestedFileName { item in if item.empty { return "a/b" }; return item.name }\n'
            '    DataRepresentation(exportedContentType: .png) { _ in Data() }.suggestedFileName({ _ in "." })\n'
            '    DataRepresentation(exportedContentType: .png) { _ in Data() }.suggestedFileName { $0.optName ?? "../bad" }\n'
            "  }\n"
            "}\n"
        )
        v = check_transferable_filename_sanitization("P.swift", strip_comments_and_strings(bad_exp), strip_comments_only(bad_exp))
        self.assertEqual(len(v), 12)

        good_exp = (
            'Text("a").fileExporter(isPresented: $p, item: f, contentTypes: [.data], defaultFilename: HCTransferableFilename.sanitize(name, fallback: "file")) { _ in }\n'
            'Text("b").fileExporter(isPresented: $p, item: f, contentTypes: [.data], defaultFilename: "HappyClaw Export") { _ in }\n'
            "struct GoodT: Transferable {\n"
            "  static var transferRepresentation: some TransferRepresentation {\n"
            "    DataRepresentation(exportedContentType: .png) { _ in Data() }\n"
            "      .exportingCondition { _ in true }\n"
            '      .suggestedFileName { HCTransferableFilename.sanitizeBase($0.name, fallback: "img", extension: "png") }\n'
            "    FileRepresentation(exportedContentType: .data) { SentTransferredFile($0.url) }\n"
            "      .suggestedFileName { $0.filename }\n"
            "    DataRepresentation(exportedContentType: .png) { _ in Data() }\n"
            '      .suggestedFileName { _ in "HappyClaw-Export.png" }\n'
            "    DataRepresentation(importedContentType: .png) { _ in GoodT() }\n"
            "  }\n"
            "}\n"
            "_ = provider.loadFileRepresentation(forTypeIdentifier: type) { @Sendable _, _ in }\n"
        )
        self.assertEqual(
            check_transferable_filename_sanitization("P.swift", strip_comments_and_strings(good_exp), strip_comments_only(good_exp)),
            [],
        )

    def test_rule3_toolbar_content_builder_available(self):
        bad = (
            "struct V: View {\n"
            "  @ToolbarContentBuilder\n"
            "  private var bar: some ToolbarContent {\n"
            "    if #available(iOS 26, *) {\n"
            "      ToolbarItem(placement: .primaryAction) { Text(\"a\") }\n"
            "    }\n"
            "  }\n"
            "}\n"
        )
        v = check_no_available_in_toolbar_builder("V.swift", strip_comments_and_strings(bad))
        self.assertEqual(len(v), 1)
        self.assertEqual(v[0].line, 4)

        good = (
            "extension View {\n"
            "  @ViewBuilder\n"
            "  func hcToolbar<C: ToolbarContent>(@ToolbarContentBuilder content: () -> C) -> some View {\n"
            "    if #available(iOS 26, *) {\n"
            "      self.toolbar { content() }\n"
            "    } else {\n"
            "      self.toolbar(content: content)\n"
            "    }\n"
            "  }\n"
            "}\n"
            "@available(iOS 26, *)\n"
            "@ToolbarContentBuilder\n"
            "private var bar26: some ToolbarContent {\n"
            '  // if #available(iOS 27, *) in comment is ignored\n'
            '  ToolbarItem(placement: .primaryAction) { Text("#available(iOS 27, *)") }\n'
            "}\n"
        )
        self.assertEqual(check_no_available_in_toolbar_builder("V.swift", strip_comments_and_strings(good)), [])

    def test_rule4_unuser_notification_center(self):
        bad = (
            "func unguarded() {\n"
            "  let c = UNUserNotificationCenter.current()\n"
            "}\n"
            "func wrongBranch() {\n"
            "  if !UserNotificationCenterAvailability.isAvailable() {\n"
            "    _ = UNUserNotificationCenter.current()\n"
            "  }\n"
            "}\n"
            "func siblingUnprotected() {\n"
            "  _ = UNUserNotificationCenter.current()\n"
            "}\n"
            "func compoundAndEarlyExit(enabled: Bool) {\n"
            "  if enabled && !UserNotificationCenterAvailability.isAvailable() { return }\n"
            "  _ = UNUserNotificationCenter.current()\n"
            "}\n"
            "func commaEarlyExit(opt: Int?) {\n"
            "  if let _ = opt, !UserNotificationCenterAvailability.isAvailable() { return }\n"
            "  _ = UNUserNotificationCenter.current()\n"
            "}\n"
            "func elseIfEarlyExit(flag: Bool) {\n"
            "  if flag { return } else if !UserNotificationCenterAvailability.isAvailable() { return }\n"
            "  _ = UNUserNotificationCenter.current()\n"
            "}\n"
            "func crossIfdefGuard() {\n"
            "  #if DEBUG\n"
            "  guard UserNotificationCenterAvailability.isAvailable() else { return }\n"
            "  #endif\n"
            "  _ = UNUserNotificationCenter.current()\n"
            "}\n"
            "func ifdefReturnInsideEarlyExit() {\n"
            "  if !UserNotificationCenterAvailability.isAvailable() {\n"
            "    #if DEBUG\n"
            "    return\n"
            "    #endif\n"
            "  }\n"
            "  _ = UNUserNotificationCenter.current()\n"
            "}\n"
        )
        self.assertEqual(len(check_guard_unuser_notification_center("A.swift", strip_comments_and_strings(bad))), 8)

        good = (
            "func guardedGuard() async {\n"
            "  guard UserNotificationCenterAvailability.isAvailable() else { return }\n"
            "  do {\n"
            "    _ = await UNUserNotificationCenter.current().notificationSettings()\n"
            "  }\n"
            "}\n"
            "func guardedIf() {\n"
            "  if UserNotificationCenterAvailability.isAvailable() {\n"
            "    _ = UNUserNotificationCenter.current()\n"
            "  }\n"
            "}\n"
            "func guardedOrEarlyExit(disabled: Bool) {\n"
            "  if disabled || !UserNotificationCenterAvailability.isAvailable() { return }\n"
            "  _ = UNUserNotificationCenter.current()\n"
            "}\n"
            "func guardedSameIfdef() {\n"
            "  #if os(iOS)\n"
            "  guard UserNotificationCenterAvailability.isAvailable() else { return }\n"
            "  _ = UNUserNotificationCenter.current()\n"
            "  #endif\n"
            "}\n"
            "func guardedBothIfdefBranches() {\n"
            "  #if DEBUG\n"
            "  guard UserNotificationCenterAvailability.isAvailable() else { return }\n"
            "  #else\n"
            "  guard UserNotificationCenterAvailability.isAvailable() else { return }\n"
            "  #endif\n"
            "  _ = UNUserNotificationCenter.current()\n"
            "}\n"
        )
        self.assertEqual(check_guard_unuser_notification_center("A.swift", strip_comments_and_strings(good)), [])
        self.assertEqual(
            check_guard_unuser_notification_center(
                "Packages/HappyClawCore/Sources/HappyClawCore/UserNotificationCenterAvailability.swift",
                strip_comments_and_strings(bad),
            ),
            [],
        )

    def test_rule5_tests_debug_symbol_guard(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            src = root / "Packages/DemoPkg/Sources/DemoPkg"
            tst = root / "Packages/DemoPkg/Tests/DemoPkgTests"
            src.mkdir(parents=True)
            tst.mkdir(parents=True)

            (src / "Feature.swift").write_text(
                "public final class Engine {\n"
                "  #if DEBUG\n"
                "  public static var debugOnlyHook: (() -> Void)?\n"
                "  public static var shared: Engine { Engine() }\n"
                "  #else\n"
                "  public static let shared = Engine()\n"
                "  #endif\n"
                "}\n"
                "#if DEBUG\n"
                "public enum DebugProbe { public static func ping() {} }\n"
                "public func debugProbe() -> Bool { true }\n"
                "#endif\n",
                encoding="utf-8",
            )
            (tst / "GoodTests.swift").write_text(
                "func releaseSafe() {\n"
                "  #expect(Engine.shared === Engine.shared)\n"
                "}\n"
                "#if DEBUG\n"
                "func debugOnlyTest() {\n"
                "  Engine.debugOnlyHook = nil\n"
                "  DebugProbe.ping()\n"
                "  #expect(debugProbe())\n"
                "}\n"
                "#endif\n",
                encoding="utf-8",
            )
            self.assertEqual(check_tests_debug_symbol_guard(root), [])

            (tst / "BadTests.swift").write_text(
                "func breaksRelease() {\n"
                "  Engine.debugOnlyHook = nil\n"
                "  DebugProbe.ping()\n"
                "  #expect(debugProbe())\n"
                "  #require(Engine.debugOnlyHook == nil)\n"
                "}\n",
                encoding="utf-8",
            )
            v = check_tests_debug_symbol_guard(root)
            self.assertEqual(len(v), 4)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="HappyClaw Apple crash-safety & platform L1 guards")
    parser.add_argument("--root", type=Path, default=ROOT, help="Repository root to scan")
    parser.add_argument(
        "--rule",
        action="append",
        choices=RULE_IDS,
        help="Run only the specified guard rule(s)",
    )
    parser.add_argument("--self-test", action="store_true", help="Run built-in unit tests")
    args = parser.parse_args(argv)

    if args.self_test:
        suite = unittest.defaultTestLoader.loadTestsFromTestCase(AppleCrashGuardUnitTests)
        result = unittest.TextTestRunner(verbosity=2).run(suite)
        return 0 if result.wasSuccessful() else 1

    rules = set(args.rule) if args.rule else None
    return check_repo(args.root, rules=rules)


if __name__ == "__main__":
    sys.exit(main())
