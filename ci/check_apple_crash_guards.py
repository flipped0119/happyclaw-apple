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
_COND_TOKEN_RE = re.compile(r"&&|\|\||!|\(|\)|[A-Za-z_]\w*(?:\s*\([^()]*\))?")
_CAN_IMPORT_RE = re.compile(r"^canImport\s*\(\s*([A-Za-z_]\w*)")
_OS_RE = re.compile(r"^os\s*\(\s*([A-Za-z_]\w*)\s*\)$")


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
        if _UI_SPLIT_RE.search(line):
            if not is_legacy_bridge or _UI_SPLIT_INST_OR_SUBCLASS_RE.search(line):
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


def _scan_chained_modifiers(code: str, start_idx: int) -> list[tuple[str, int, int]]:
    """Walk trailing closures and chained `.member` calls after a Swift expression.

    Returns `[(member_name, open_paren_or_-1, close_paren_or_-1)]`.
    """
    n = len(code)
    i = start_idx
    modifiers: list[tuple[str, int, int]] = []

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
            modifiers.append((member_name, open_p, close_p))
            # Consume trailing closure(s) attached to this modifier
            while i < n:
                skip_ws()
                if i < n and code[i] == "{":
                    close_b = find_matching_delim(code, i, "{", "}")
                    i = close_b + 1
                else:
                    lm2 = re.match(r"[A-Za-z_]\w*\s*:\s*\{", code[i:])
                    if lm2:
                        brace_idx = i + lm2.end() - 1
                        close_b = find_matching_delim(code, brace_idx, "{", "}")
                        i = close_b + 1
                    else:
                        break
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
            # If `.suggestedFileName(...)` is passed a direct parenthesized expression (not closure),
            # reject `nil` or unsafe string literals.
            for _, mod_open, mod_close in suggested_mods:
                if mod_open != -1 and mod_close != -1:
                    raw_expr = no_comments[mod_open + 1 : mod_close].strip()
                    if raw_expr == "nil" or (
                        raw_expr.startswith(('"', "#")) and not _is_safe_static_filename_literal(raw_expr)
                    ):
                        line_no = line_number_at(code, mod_open)
                        violations.append(
                            Violation(
                                rule="transferable-filename-sanitization",
                                path=posix_path,
                                line=line_no,
                                message=(
                                    f"{kind}.suggestedFileName must not pass nil or an unsafe/empty literal "
                                    "(triggers iOS 27.3 NSFileWrapper SIGABRT)."
                                ),
                                fix='Pass HCTransferableFilename.sanitize(...) or a safe non-empty filename.',
                            )
                        )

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
_GUARD_AVAIL_RE = re.compile(
    rf"\bguard\b(?P<cond>[^{{;}}]*?)(?<!\!)\b{_AVAIL_CALL_STR}(?P<tail>[^{{;}}]*?)\belse\s*\{{",
    re.S,
)
_IF_AVAIL_HEADER_RE = re.compile(
    rf"\bif\b(?P<cond>[^{{;}}]*?)(?<!\!)\b{_AVAIL_CALL_STR}(?P<tail>[^{{;}}]*)$",
    re.S,
)
_EARLY_EXIT_IF_NOT_AVAIL_RE = re.compile(
    rf"\bif\b[^{{;}}]*?(?:!\s*{_AVAIL_CALL_STR}|{_AVAIL_CALL_STR}\s*==\s*false)\s*\{{",
    re.S,
)
_SCOPE_BOUNDARY_RE = re.compile(
    r"\b(?:func|init|deinit|subscript|struct|class|enum|actor|extension|protocol)\b"
)
_CONTROL_HEADER_RE = re.compile(r"\b(?:if|else|for|while|repeat|do|catch|switch|guard|defer)\b")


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


def _condition_is_positive_conjunction(before: str, after: str) -> bool:
    if "||" in before or "||" in after:
        return False
    if re.search(r"==\s*false\b|!=\s*true\b", after):
        return False
    # Reject negated `!` separated by whitespace immediately before the call.
    if re.search(r"!\s*$", before):
        return False
    return True


def _has_dominating_un_availability_guard(code: str, call_pos: int) -> bool:
    enclosing = enclosing_brace_positions(code, call_pos)
    for brace_open in enclosing:
        header = _statement_header_before_brace(code, brace_open)

        # Case 1: Enclosed directly by `if ... UserNotificationCenterAvailability.isAvailable() { ... }`
        # (and not inside an `else` branch).
        if not re.search(r"\belse\s*$", header.rstrip()):
            im = _IF_AVAIL_HEADER_RE.search(header)
            if im and _condition_is_positive_conjunction(im.group("cond"), im.group("tail")):
                return True

        # Case 2: Preceding top-level `guard UserNotificationCenterAvailability.isAvailable() else { ... }`
        # or early-exit `if !UserNotificationCenterAvailability.isAvailable() { return/throw }` in this block.
        prefix = code[brace_open + 1 : call_pos]
        # Walk top-level statements inside `prefix` by scanning guards/ifs whose `{ ... }` closes before `call_pos`.
        masked = _mask_nested_braces(prefix)
        for gm in _GUARD_AVAIL_RE.finditer(prefix):
            # Ensure the `guard` keyword is at top level of this block (not inside a nested block).
            if masked[gm.start() : gm.start() + 5] != "guard":
                continue
            if not _condition_is_positive_conjunction(gm.group("cond"), gm.group("tail")):
                continue
            else_open = gm.end() - 1
            else_close = find_matching_delim(prefix, else_open, "{", "}")
            if else_close < len(prefix):
                return True

        for em in _EARLY_EXIT_IF_NOT_AVAIL_RE.finditer(prefix):
            if masked[em.start() : em.start() + 2] != "if":
                continue
            if_open = em.end() - 1
            if_close = find_matching_delim(prefix, if_open, "{", "}")
            if if_close < len(prefix):
                body = prefix[if_open + 1 : if_close]
                if re.search(r"\b(?:return|throw)\b", body) and not re.search(r"\bif\b", body):
                    return True

        # Stop climbing once we exit a function / initializer / computed property / type body.
        if _SCOPE_BOUNDARY_RE.search(header):
            return False
        if re.search(r"\b(?:var|let)\b", header) and "=" not in header and not _CONTROL_HEADER_RE.search(header):
            return False

    return False


def check_guard_unuser_notification_center(posix_path: str, code: str) -> list[Violation]:
    if posix_path in UN_AVAILABILITY_ALLOWLIST_FILES:
        return []

    violations: list[Violation] = []
    for m in _UN_CURRENT_RE.finditer(code):
        if not _has_dominating_un_availability_guard(code, m.start()):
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
        if line.lstrip().startswith("#"):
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
            if line.lstrip().startswith("#"):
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
            "  }\n"
            "}\n"
        )
        v = check_transferable_filename_sanitization("P.swift", strip_comments_and_strings(bad_exp), strip_comments_only(bad_exp))
        self.assertEqual(len(v), 5)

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
        )
        self.assertEqual(len(check_guard_unuser_notification_center("A.swift", strip_comments_and_strings(bad))), 3)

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
                "#endif\n",
                encoding="utf-8",
            )
            (tst / "GoodTests.swift").write_text(
                "func releaseSafe() {\n"
                "  _ = Engine.shared\n"
                "}\n"
                "#if DEBUG\n"
                "func debugOnlyTest() {\n"
                "  Engine.debugOnlyHook = nil\n"
                "  DebugProbe.ping()\n"
                "}\n"
                "#endif\n",
                encoding="utf-8",
            )
            self.assertEqual(check_tests_debug_symbol_guard(root), [])

            (tst / "BadTests.swift").write_text(
                "func breaksRelease() {\n"
                "  Engine.debugOnlyHook = nil\n"
                "  DebugProbe.ping()\n"
                "}\n",
                encoding="utf-8",
            )
            v = check_tests_debug_symbol_guard(root)
            self.assertEqual(len(v), 2)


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
