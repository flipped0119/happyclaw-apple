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

from __future__ import annotations

from collections import Counter
import json
import math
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
    r"(?:\bUserDefaults\b[^\n]*|\b(?:[A-Za-z_][A-Za-z0-9_]*)?[Dd]efaults\b)\s*\.\s*synchronize\s*\(\s*\)"
)
TIMELINE_ANIMATION_START_RE = re.compile(r"\bTimelineView\s*\(\s*\.animation\b")
GLOBAL_FRAME_RE = re.compile(r"\.\s*frame\s*\(\s*in\s*:\s*\.global\s*\)")

# Pattern rules: non-ratchet rules fail on any hit; ratchet rules compare against baseline JSON.
IMMEDIATE_RULES = {
    "formatter-instance": FORMATTER_RE,
    "defaults-synchronize": DEFAULTS_SYNC_RE,
}
RATCHET_RULES = {
    "window-frame": GLOBAL_FRAME_RE,
}

STATIC_DECL_RE = re.compile(r"\b(?:static|lazy)\s+(?:let|var)\b")
NON_INIT_BLOCK_RE = re.compile(
    r"\b(?:func|init|deinit|subscript|struct|class|enum|actor|extension|protocol)\b"
)
CONTROL_FLOW_BLOCK_RE = re.compile(
    r"\b(?:if|else|for|while|repeat|do|catch|switch|guard|defer)\b"
)

CACHE_CLOSURE_DECL_RE = re.compile(
    r"\b(?:let|var)\s+(\w+)\s*:\s*NSCache\s*<[^=\n]*>\s*=\s*\{"
)
CACHE_DIRECT_DECL_RE = re.compile(
    r"\b(?:let|var)\s+(\w+)\s*(?:"
    r":\s*NSCache\s*<[^=\n]*>\s*=\s*(?:NSCache\s*<|\.init\s*\()"
    r"|=\s*NSCache\s*<"
    r")"
)
INT_CAST_NAMES = frozenset({"Int", "Int8", "Int16", "Int32", "Int64", "UInt", "UInt8", "UInt16", "UInt32", "UInt64"})
FLOAT_CAST_NAMES = frozenset({"Double", "Float"})
NUMERIC_CAST_NAMES = INT_CAST_NAMES | FLOAT_CAST_NAMES
SWIFT_ZERO_MEMBER_RE = re.compile(
    r"(?<![A-Za-z0-9_])(?:(?:Int|Int8|Int16|Int32|Int64|UInt|UInt8|UInt16|UInt32|UInt64|Double|Float)\s*)?\.\s*zero\b"
)
SWIFT_NUM_TOKEN_RE = re.compile(
    r"""
    \s*(?:
        (?P<hexfloat>0[xX][0-9A-Fa-f_]+(?:\.[0-9A-Fa-f_]+)?[pP][+-]?[0-9_]+)
      | (?P<radix>0[xXbBoO][0-9A-Fa-f_]+)
      | (?P<float>[0-9][0-9_]*(?:\.[0-9][0-9_]*)?[eE][+-]?[0-9_]+|[0-9][0-9_]*\.[0-9][0-9_]*)
      | (?P<int>[0-9][0-9_]*)
      | (?P<ident>[A-Za-z_][A-Za-z0-9_]*)
      | (?P<op><<|>>|[+\-*/%&|^~()])
      | (?P<bad>.)
    )
    """,
    re.VERBOSE,
)
RETURN_IDENT_RE = re.compile(r"\breturn\s+(\w+)\b")

EXCLUDED_DIRS = {".build", "DerivedData", "Tests", "UITests", "HappyClawDemo"}


def _strip_range(src: str, out: list[str], start: int, end: int, stop_on_close_paren: bool = False) -> int:
    """Strip comments and string literals in `src[start:end]` while preserving Swift string interpolations."""
    i = start
    paren_depth = 0
    while i < end:
        ch = src[i]
        if stop_on_close_paren:
            if ch == "(":
                paren_depth += 1
            elif ch == ")":
                if paren_depth == 0:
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
        # Raw / multiline / standard string literals
        if ch == "#" or ch == '"':
            hashes = 0
            j = i
            while j < end and src[j] == "#":
                hashes += 1
                j += 1
            if j < end and src[j] == '"':
                is_multiline = j + 2 < end and src[j : j + 3] == '"""'
                delim_len = 3 if is_multiline else 1
                end_delim = ('"""' if is_multiline else '"') + ("#" * hashes)
                for k in range(i, j + delim_len):
                    out[k] = " "
                i = j + delim_len
                while i < end:
                    if src.startswith(end_delim, i):
                        for k in range(i, i + len(end_delim)):
                            out[k] = " "
                        i += len(end_delim)
                        break
                    # Handle backslash escape or Swift string interpolation `\#*(` when hashes match
                    if src[i] == "\\" and i + 1 + hashes < end and src[i + 1 : i + 1 + hashes] == "#" * hashes:
                        next_idx = i + 1 + hashes
                        if src[next_idx] == "(":
                            for k in range(i, next_idx + 1):
                                if out[k] != "\n":
                                    out[k] = " "
                            i = _strip_range(src, out, next_idx + 1, end, stop_on_close_paren=True)
                            continue
                        for k in range(i, min(end, next_idx + 1)):
                            if out[k] != "\n":
                                out[k] = " "
                        i = next_idx + 1
                        continue
                    if out[i] != "\n":
                        out[i] = " "
                    i += 1
                continue
        i += 1
    return i


def strip_comments_and_strings(src: str) -> str:
    """Return `src` with Swift comments and string literals replaced by spaces, preserving newlines and interpolations."""
    out = list(src)
    _strip_range(src, out, 0, len(src))
    return "".join(out)


def find_matching_delim(code: str, open_idx: int, open_ch: str, close_ch: str) -> int:
    """Return index of matching `close_ch` for `open_ch` at `open_idx`, or len(code) if unclosed."""
    depth = 0
    for i in range(open_idx, len(code)):
        if code[i] == open_ch:
            depth += 1
        elif code[i] == close_ch:
            depth -= 1
            if depth == 0:
                return i
    return len(code)


def find_matching_brace(code: str, open_idx: int) -> int:
    """Return index of matching `}` for `{` at `open_idx`, or len(code) if unclosed."""
    return find_matching_delim(code, open_idx, "{", "}")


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


def statement_prefix_before(code: str, pos: int) -> str:
    """Return the current declaration/statement snippet leading up to `pos` without crossing scopes."""
    # Stop at the nearest `{`, `}`, `;`, or declaration/statement boundary before `pos`.
    start = pos
    paren_depth = 0
    bracket_depth = 0
    while start > 0:
        ch = code[start - 1]
        if ch == ")":
            paren_depth += 1
        elif ch == "(":
            if paren_depth == 0:
                break
            paren_depth -= 1
        elif ch == "]":
            bracket_depth += 1
        elif ch == "[":
            if bracket_depth == 0:
                break
            bracket_depth -= 1
        elif paren_depth == 0 and bracket_depth == 0:
            if ch in "{};":
                break
            if ch == "\n":
                prev_line = code[code.rfind("\n", 0, start - 1) + 1 : start - 1].rstrip()
                # Join lines when previous line clearly continues the expression, or when current line starts with `.`
                cur_rest = code[start:pos].lstrip()
                if prev_line and not prev_line.endswith(("=", ",", "(", "[", "+", "-", "*", "/", ".", ":", "->", "??", "?", "&&", "||")) and not cur_rest.startswith("."):
                    break
        start -= 1
    return code[start:pos]


def _header_has_static_stored_eq(prefix: str) -> bool:
    """True when `prefix` declares a `static`/`lazy` stored property with `=` (not a computed property or func)."""
    m = STATIC_DECL_RE.search(prefix)
    if not m:
        return False
    after_decl = prefix[m.end() :]
    if NON_INIT_BLOCK_RE.search(prefix[: m.start()]) or NON_INIT_BLOCK_RE.search(after_decl):
        return False
    return "=" in after_decl


def is_in_static_initializer(code: str, match_start: int) -> bool:
    """True when `match_start` is inside a one-time `static`/`lazy` stored property initializer."""
    direct_prefix = statement_prefix_before(code, match_start)
    if _header_has_static_stored_eq(direct_prefix):
        return True

    # Walk enclosing `{ ... }` blocks from innermost to outermost.
    for brace_open in enclosing_brace_positions(code, match_start):
        header = statement_prefix_before(code, brace_open)
        if _header_has_static_stored_eq(header):
            eq_idx = header.rfind("=")
            between_eq_and_brace = header[eq_idx + 1 :].strip()
            if between_eq_and_brace:
                # e.g. `static let fmts = ["yyyy"].map { ... }`
                return True
            # Bare closure `static let x: T = { ... }()` must be immediately invoked.
            brace_close = find_matching_brace(code, brace_open)
            after_close = code[brace_close + 1 :].lstrip()
            if after_close.startswith("("):
                return True
            return False
        # Stop climbing once we hit a computed property (`var x: T {`), function, or type boundary.
        if NON_INIT_BLOCK_RE.search(header):
            return False
        if re.search(r"\b(?:let|var)\b", header) and "=" not in header:
            return False
        # Control-flow blocks (`if`, `for`, `do`, ...) or nested helper closures inside an outer static init keep climbing.
        if not CONTROL_FLOW_BLOCK_RE.search(header) and not re.search(r"\.\s*\w+\s*(?:\([^)]*\))?\s*$", header):
            # Unknown non-control-flow block with no `=`: stop to avoid misclassifying computed properties.
            if "=" not in header:
                return False
    return False


def _strip_outer_parens(expr: str) -> str:
    s = expr.strip()
    while len(s) >= 2 and s[0] == "(" and s[-1] == ")":
        if find_matching_delim(s, 0, "(", ")") == len(s) - 1:
            s = s[1:-1].strip()
        else:
            break
    return s


class _SwiftConstParser:
    """Recursive-descent evaluator for constant Swift numeric expressions using Swift precedence."""

    def __init__(self, tokens: list[tuple[str, str]]) -> None:
        self.tokens = tokens
        self.pos = 0

    def peek(self) -> tuple[str, str] | None:
        return self.tokens[self.pos] if self.pos < len(self.tokens) else None

    def consume(self) -> tuple[str, str]:
        tok = self.tokens[self.pos]
        self.pos += 1
        return tok

    def parse(self) -> int | float | None:
        val = self._parse_additive()
        if val is None or self.pos != len(self.tokens):
            return None
        return val

    # Swift AdditionPrecedence: +, -, |, ^ (left-associative)
    def _parse_additive(self) -> int | float | None:
        left = self._parse_multiplicative()
        if left is None:
            return None
        while (tok := self.peek()) is not None and tok[0] == "op" and tok[1] in ("+", "-", "|", "^"):
            op = self.consume()[1]
            right = self._parse_multiplicative()
            if right is None:
                return None
            if op == "+":
                left = left + right
            elif op == "-":
                left = left - right
            elif isinstance(left, int) and isinstance(right, int):
                left = (left | right) if op == "|" else (left ^ right)
            else:
                return None
        return left

    # Swift MultiplicationPrecedence: *, /, %, & (left-associative)
    def _parse_multiplicative(self) -> int | float | None:
        left = self._parse_shift()
        if left is None:
            return None
        while (tok := self.peek()) is not None and tok[0] == "op" and tok[1] in ("*", "/", "%", "&"):
            op = self.consume()[1]
            right = self._parse_shift()
            if right is None:
                return None
            if op == "*":
                left = left * right
            elif op == "/":
                if right == 0:
                    return None
                if isinstance(left, int) and isinstance(right, int):
                    quot = abs(left) // abs(right)
                    left = -quot if (left < 0) ^ (right < 0) else quot
                else:
                    left = left / right
            elif op == "%":
                if right == 0:
                    return None
                if isinstance(left, int) and isinstance(right, int):
                    rem = abs(left) % abs(right)
                    left = -rem if left < 0 else rem
                else:
                    return None
            elif isinstance(left, int) and isinstance(right, int):
                left = left & right
            else:
                return None
        return left

    # Swift BitwiseShiftPrecedence: <<, >> (higher than * and +, left-associative)
    def _parse_shift(self) -> int | float | None:
        left = self._parse_unary()
        if left is None:
            return None
        while (tok := self.peek()) is not None and tok[0] == "op" and tok[1] in ("<<", ">>"):
            op = self.consume()[1]
            right = self._parse_unary()
            if right is None or not isinstance(left, int) or not isinstance(right, int):
                return None
            if right < 0:
                return None
            # Swift `Int` is 64-bit signed on supported Apple platforms:
            # shifting by >= 64 clears positive values (and `1 << 63` wraps to Int.min < 0).
            if op == "<<":
                if right >= 64:
                    left = 0
                else:
                    masked = (left << right) & ((1 << 64) - 1)
                    left = masked - (1 << 64) if masked >= (1 << 63) else masked
            else:
                if right >= 64:
                    left = -1 if left < 0 else 0
                else:
                    left = left >> right
        return left

    def _parse_unary(self) -> int | float | None:
        tok = self.peek()
        if tok is not None and tok[0] == "op" and tok[1] in ("+", "-", "~"):
            op = self.consume()[1]
            val = self._parse_unary()
            if val is None:
                return None
            if op == "+":
                return +val
            if op == "-":
                return -val
            if isinstance(val, int):
                return ~val
            return None
        return self._parse_primary()

    def _parse_primary(self) -> int | float | None:
        tok = self.peek()
        if tok is None:
            return None
        kind, text = tok
        if kind == "op" and text == "(":
            self.consume()
            val = self._parse_additive()
            closing = self.peek()
            if val is None or closing != ("op", ")"):
                return None
            self.consume()
            return val
        if kind == "ident" and text in NUMERIC_CAST_NAMES:
            self.consume()
            if self.peek() != ("op", "("):
                return None
            self.consume()
            val = self._parse_additive()
            if val is None or self.peek() != ("op", ")"):
                return None
            self.consume()
            if text in INT_CAST_NAMES:
                if not math.isfinite(val):
                    return None
                return int(val)
            return float(val)
        if kind == "hexfloat":
            self.consume()
            try:
                return float.fromhex(text.replace("_", ""))
            except ValueError:
                return None
        if kind == "radix":
            self.consume()
            raw = text.replace("_", "")
            prefix, digits = raw[:2].lower(), raw[2:]
            if not digits:
                return None
            base = {"0x": 16, "0b": 2, "0o": 8}[prefix]
            try:
                return int(digits, base)
            except ValueError:
                return None
        if kind == "float":
            self.consume()
            try:
                return float(text.replace("_", ""))
            except ValueError:
                return None
        if kind == "int":
            self.consume()
            try:
                return int(text.replace("_", ""), 10)
            except ValueError:
                return None
        return None


def _eval_swift_numeric_expr(expr: str) -> int | float | None:
    """Safely evaluate a constant Swift numeric expression, or return None if symbolic/dynamic."""
    normalized = SWIFT_ZERO_MEMBER_RE.sub("0", expr.strip())
    if not normalized:
        return None
    tokens: list[tuple[str, str]] = []
    for m in SWIFT_NUM_TOKEN_RE.finditer(normalized):
        kind = m.lastgroup
        if kind is None or kind == "bad":
            return None
        tokens.append((kind, m.group(kind)))
    if not tokens:
        return None
    return _SwiftConstParser(tokens).parse()


def _is_positive_limit_expr(rhs: str) -> bool:
    cleaned = _strip_outer_parens(rhs)
    if not cleaned:
        return False
    val = _eval_swift_numeric_expr(cleaned)
    if val is not None:
        return val > 0
    # Symbolic/runtime limit expression (e.g. `memoryCostLimit`, `Self.maxCount`).
    return True


def evaluate_cache_limit_states(
    snippet: str,
    var_name: str,
    initial: dict[str, bool] | None = None,
) -> dict[str, bool]:
    """Track final boundedness of `countLimit` and `totalCostLimit` on `var_name` in lexical order."""
    state: dict[str, bool] = {
        "countLimit": bool(initial.get("countLimit", False)) if initial else False,
        "totalCostLimit": bool(initial.get("totalCostLimit", False)) if initial else False,
    }
    pat = re.compile(
        rf"(?:\bself\s*\.\s*|(?<!\.))\b{re.escape(var_name)}\s*\.\s*(countLimit|totalCostLimit)\s*"
        rf"(?:(\*=)|(?<![=!<>+\-*/%&|^])=(?!=))\s*([^\n;}}]+)"
    )
    for m in pat.finditer(snippet):
        prop = m.group(1)
        is_mul_assign = m.group(2) is not None
        rhs = m.group(3)
        if is_mul_assign:
            val = _eval_swift_numeric_expr(_strip_outer_parens(rhs))
            if val is not None and val <= 0:
                state[prop] = False
        else:
            state[prop] = _is_positive_limit_expr(rhs)
    return state


def has_positive_cache_limit(snippet: str, var_name: str) -> bool:
    """True when `snippet` leaves `countLimit` or `totalCostLimit` on `var_name` positive."""
    return any(evaluate_cache_limit_states(snippet, var_name).values())


def _mask_shadowing_nested_scopes(scope_text: str, scope_offset: int, var_name: str, decl_pos: int) -> str:
    """Mask nested `{ ... }` blocks inside `scope_text` that redeclare `var_name`."""
    redecl_re = re.compile(rf"\b(?:let|var)\s+{re.escape(var_name)}\b")
    rel_decl = decl_pos - scope_offset
    chars = list(scope_text)
    for rm in redecl_re.finditer(scope_text):
        if rm.start() <= rel_decl < rm.end() or abs(rm.start() - rel_decl) == 0:
            continue
        inner_braces = enclosing_brace_positions(scope_text, rm.start())
        # Ignore the outermost brace at index 0 (which is `scope_text` itself)
        nested = [b for b in inner_braces if b > 0]
        if nested:
            open_b = nested[0]
            close_b = find_matching_brace(scope_text, open_b)
            for idx in range(open_b, min(close_b + 1, len(chars))):
                if chars[idx] != "\n":
                    chars[idx] = " "
    return "".join(chars)


def find_unbounded_caches(src: str) -> list[tuple[str, int]]:
    """Return `[(name, line)]` for each `NSCache` lacking a non-zero `countLimit` or `totalCostLimit`."""
    raw_lines = src.splitlines()
    code = strip_comments_and_strings(src)
    covered_spans: list[tuple[int, int]] = []
    unbounded: list[tuple[str, int]] = []

    def enclosing_scope_text(pos: int) -> tuple[str, int]:
        braces = enclosing_brace_positions(code, pos)
        if braces:
            open_b = braces[0]
            close_b = find_matching_brace(code, open_b)
            return code[open_b : close_b + 1], open_b
        return code, 0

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
        # Require the non-zero limit to be set on each returned cache instance in its lexical scope
        # (ignoring deeper nested blocks that shadow the same name or unrelated local caches).
        return_matches = list(RETURN_IDENT_RE.finditer(body))

        def _closure_return_states(target: str, return_pos: int | None) -> dict[str, bool]:
            decl_pat = re.compile(rf"\b(?:let|var)\s+{re.escape(target)}\b")
            enclosing = enclosing_brace_positions(body, return_pos) if return_pos is not None else [0]
            if not enclosing:
                enclosing = [0]
            chosen_scope_open = 0
            chosen_decl_pos = -1
            for scope_open in enclosing:
                scope_close = find_matching_brace(body, scope_open)
                scope_slice = body[scope_open : scope_close + 1]
                for dm in decl_pat.finditer(scope_slice):
                    nested = [b for b in enclosing_brace_positions(scope_slice, dm.start()) if b > 0]
                    if not nested:
                        chosen_scope_open = scope_open
                        chosen_decl_pos = scope_open + dm.start()
                        break
                if chosen_decl_pos != -1:
                    break
            scope_close = find_matching_brace(body, chosen_scope_open)
            sub_end = return_pos if return_pos is not None else scope_close + 1
            sub_body = body[chosen_scope_open : min(sub_end, scope_close + 1)]
            masked_body = _mask_shadowing_nested_scopes(sub_body, chosen_scope_open, target, chosen_decl_pos)
            return evaluate_cache_limit_states(masked_body, target)

        if return_matches:
            initial_states = [_closure_return_states(rm.group(1), rm.start()) for rm in return_matches]
        else:
            direct_names = [dm.group(1) for dm in CACHE_DIRECT_DECL_RE.finditer(body)]
            initial_states = (
                [_closure_return_states(target, None) for target in direct_names]
                if direct_names
                else [{"countLimit": False, "totalCostLimit": False}]
            )

        # Apply any subsequent assignments on the owning property in its enclosing scope
        # independently to each returned target (with the closure body masked out so local
        # names inside the closure never collide).
        scope_text, scope_offset = enclosing_scope_text(m.start())
        scope_chars = list(scope_text)
        rel_s = max(0, brace_open - scope_offset)
        rel_e = min(len(scope_chars), brace_close + 1 - scope_offset)
        for idx in range(rel_s, rel_e):
            if scope_chars[idx] != "\n":
                scope_chars[idx] = " "
        masked_scope = _mask_shadowing_nested_scopes("".join(scope_chars), scope_offset, name, m.start())
        final_states = [
            evaluate_cache_limit_states(masked_scope, name, initial=state)
            for state in initial_states
        ]
        if all(any(state.values()) for state in final_states):
            continue
        unbounded.append((name, line))

    # 2. Direct constructions: `let cache = NSCache<K, V>()` or `let cache: NSCache<K, V> = .init()`
    for m in CACHE_DIRECT_DECL_RE.finditer(code):
        if any(start <= m.start() < end for start, end in covered_spans):
            continue
        name = m.group(1)
        line = code.count("\n", 0, m.start()) + 1
        if PERF_OK_RE.search(raw_lines[line - 1]):
            continue
        scope_text, scope_offset = enclosing_scope_text(m.start())
        # Mask any nested closure-initialized cache blocks inside the same scope so unrelated locals don't match.
        scope_chars = list(scope_text)
        for start, end in covered_spans:
            rel_s = max(0, start - scope_offset)
            rel_e = min(len(scope_chars), end - scope_offset)
            for idx in range(rel_s, rel_e):
                if scope_chars[idx] != "\n":
                    scope_chars[idx] = " "
        masked_scope = _mask_shadowing_nested_scopes("".join(scope_chars), scope_offset, name, m.start())
        if has_positive_cache_limit(masked_scope, name):
            continue
        unbounded.append((name, line))

    return sorted(unbounded, key=lambda x: (x[1], x[0]))


def _has_top_level_paused_label(args: str) -> bool:
    """True when `paused:` appears as a top-level argument label inside `.animation(...)`."""
    depth = 0
    top_chars: list[str] = []
    for ch in args:
        if ch in "([{":
            depth += 1
            top_chars.append(" ")
        elif ch in ")]}":
            depth = max(0, depth - 1)
            top_chars.append(" ")
        elif depth == 0:
            top_chars.append(ch)
        else:
            top_chars.append(" ")
    return bool(re.search(r"(?:^|,)\s*paused\s*:", "".join(top_chars)))


def find_unpaused_timeline_hits(code: str, raw_lines: list[str]) -> list[int]:
    """Return 1-based line numbers of `TimelineView(.animation...)` lacking a `paused:` argument."""
    hits: list[int] = []
    n = len(code)
    for m in TIMELINE_ANIMATION_START_RE.finditer(code):
        line = code.count("\n", 0, m.start()) + 1
        if PERF_OK_RE.search(raw_lines[line - 1]):
            continue
        idx = m.end()
        while idx < n and code[idx].isspace():
            idx += 1
        if idx < n and code[idx] == ")":
            hits.append(line)
        elif idx < n and code[idx] == "(":
            close_idx = find_matching_delim(code, idx, "(", ")")
            args = code[idx + 1 : close_idx]
            if not _has_top_level_paused_label(args):
                hits.append(line)
    return hits


def find_pattern_hits(src: str) -> tuple[list[tuple[str, int]], list[tuple[str, int]]]:
    """Return `(immediate_hits, ratchet_hits)` as lists of `(rule, line)`."""
    raw_lines = src.splitlines()
    code = strip_comments_and_strings(src)
    immediate: list[tuple[str, int]] = []
    ratchet: list[tuple[str, int]] = []

    for rule, pattern in IMMEDIATE_RULES.items():
        for m in pattern.finditer(code):
            line = code.count("\n", 0, m.start()) + 1
            if PERF_OK_RE.search(raw_lines[line - 1]):
                continue
            if rule == "formatter-instance" and is_in_static_initializer(code, m.start()):
                continue
            immediate.append((rule, line))

    for line in find_unpaused_timeline_hits(code, raw_lines):
        immediate.append(("unpaused-animation", line))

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
        # Explicit zero limits mean unbounded in Foundation and must fail
        self.assertEqual(
            find_unbounded_caches(
                "let cache = NSCache<NSString, NSData>()\n"
                "cache.countLimit = 0\n"
            ),
            [("cache", 1)],
        )
        # Limit set on an unrelated object inside closure or in a different scope must not mask unbounded cache
        self.assertEqual(
            find_unbounded_caches(
                "private let cache: NSCache<NSString, NSData> = {\n"
                "    other.countLimit = 10\n"
                "    let c = NSCache<NSString, NSData>()\n"
                "    return c\n"
                "}()"
            ),
            [("cache", 1)],
        )
        self.assertEqual(
            find_unbounded_caches(
                "struct A { let cache = NSCache<NSString, NSData>() }\n"
                "struct B { let cache = NSCache<NSString, NSData>(); init() { cache.countLimit = 32 } }\n"
            ),
            [("cache", 1)],
        )
        # Comparison operators (`==`) and parenthesized zero literals must not count as bounds
        self.assertEqual(
            find_unbounded_caches(
                "let c = NSCache<NSString, NSString>()\n"
                "if c.countLimit == 0 {}\n"
            ),
            [("c", 1)],
        )
        self.assertEqual(
            find_unbounded_caches(
                "let c = NSCache<NSString, NSString>()\n"
                "c.countLimit = (0)\n"
            ),
            [("c", 1)],
        )
        # Shadowed local variable in nested method must not mask an unbounded outer property
        self.assertEqual(
            find_unbounded_caches(
                "class C {\n"
                "    let c = NSCache<NSString, NSString>()\n"
                "    func f() { let c = NSCache<NSString, NSString>(); c.countLimit = 1 }\n"
                "}\n"
            ),
            [("c", 2)],
        )
        # Type-inferred `.init()` declaration must be checked
        self.assertEqual(
            find_unbounded_caches("let cache: NSCache<NSString, NSString> = .init()\n"),
            [("cache", 1)],
        )
        # Closure-initialized cache must check the actual returned variable in its lexical scope
        self.assertEqual(
            find_unbounded_caches(
                "private let cache: NSCache<NSString, NSData> = {\n"
                "    let c = NSCache<NSString, NSData>()\n"
                "    do {\n"
                "        let c = NSCache<NSString, NSData>()\n"
                "        c.countLimit = 20\n"
                "    }\n"
                "    return c\n"
                "}()\n"
            ),
            [("cache", 1)],
        )
        self.assertEqual(
            find_unbounded_caches(
                "private let cache: NSCache<NSString, NSData> = {\n"
                "    let other = NSCache<NSString, NSData>()\n"
                "    other.countLimit = 20\n"
                "    let c = NSCache<NSString, NSData>()\n"
                "    return c\n"
                "}()\n"
            ),
            [("cache", 1)],
        )
        # FLP-493: non-decimal zero literals, constant zero/negative expressions, and overwrite-to-zero
        for zero_expr in (
            "0x0",
            "0x00_00",
            "0x_0",
            "0b0",
            "0b00_00",
            "0o0",
            "00",
            "0e0",
            "0.0e10",
            "0x0p0",
            "0x0.0p+4",
            "Int.zero",
            ".zero",
            "Int(0)",
            "Int(0x0)",
            "Int(0.5)",
            "Int(-0.9)",
            "1 - 1",
            "1 << 2 - 4",
            "(2 + 3) - 5",
            "0 * 1024",
            "0 << 8",
            "1 << 64",
            "1 << 63",
            "1 >> 64",
            "1 & 2",
            "5 ^ 5",
            "1 / 2",
            "-1",
            "-0x10",
            "~0",
        ):
            with self.subTest(zero_expr=zero_expr):
                self.assertEqual(
                    find_unbounded_caches(
                        f"let c = NSCache<NSString, NSString>()\nc.countLimit = {zero_expr}\n"
                    ),
                    [("c", 1)],
                )
        # Positive non-decimal / arithmetic expressions still pass
        for pos_expr in ("0x40", "1 << 6", "16 * 1024 * 1024", "Int(64)", "memoryCostLimit"):
            with self.subTest(pos_expr=pos_expr):
                self.assertEqual(
                    find_unbounded_caches(
                        f"let c = NSCache<NSString, NSString>()\nc.totalCostLimit = {pos_expr}\n"
                    ),
                    [],
                )
        # Setting a positive limit then overwriting it to zero leaves the cache unbounded
        self.assertEqual(
            find_unbounded_caches(
                "let c = NSCache<NSString, NSString>()\n"
                "c.countLimit = 64\n"
                "c.countLimit = 0\n"
            ),
            [("c", 1)],
        )
        self.assertEqual(
            find_unbounded_caches(
                "let c = NSCache<NSString, NSString>()\n"
                "c.countLimit = 64\n"
                "c.countLimit = 1 - 1\n"
            ),
            [("c", 1)],
        )
        self.assertEqual(
            find_unbounded_caches(
                "let c = NSCache<NSString, NSString>()\n"
                "c.countLimit = 64\n"
                "c.countLimit *= 0\n"
            ),
            [("c", 1)],
        )
        # Overwriting one limit to zero while the other limit remains positive is still bounded
        self.assertEqual(
            find_unbounded_caches(
                "let c = NSCache<NSString, NSString>()\n"
                "c.countLimit = 64\n"
                "c.totalCostLimit = 0\n"
            ),
            [],
        )
        # Overwriting a closure-initialized cache's limit to zero in the enclosing scope must fail
        self.assertEqual(
            find_unbounded_caches(
                "final class Holder {\n"
                "    private let cache: NSCache<NSString, NSData> = {\n"
                "        let c = NSCache<NSString, NSData>()\n"
                "        c.countLimit = 64\n"
                "        return c\n"
                "    }()\n"
                "    init() {\n"
                "        self.cache.countLimit = 0x0\n"
                "    }\n"
                "}\n"
            ),
            [("cache", 2)],
        )
        # Closure sets both limits; enclosing scope clears only countLimit -> totalCostLimit still bounds it
        self.assertEqual(
            find_unbounded_caches(
                "final class Holder {\n"
                "    private let cache: NSCache<NSString, NSData> = {\n"
                "        let c = NSCache<NSString, NSData>()\n"
                "        c.countLimit = 64\n"
                "        c.totalCostLimit = 1024\n"
                "        return c\n"
                "    }()\n"
                "    init() {\n"
                "        cache.countLimit = 0\n"
                "    }\n"
                "}\n"
            ),
            [],
        )
        # Early return before limit assignment leaves the early-returned cache unbounded
        self.assertEqual(
            find_unbounded_caches(
                "final class Holder {\n"
                "    private let cache: NSCache<NSString, NSData> = {\n"
                "        let a = NSCache<NSString, NSData>()\n"
                "        if fast { return a }\n"
                "        a.countLimit = 64\n"
                "        return a\n"
                "    }()\n"
                "}\n"
            ),
            [("cache", 2)],
        )
        # Multi-return closure where branch A sets countLimit and branch B sets totalCostLimit stays bounded
        self.assertEqual(
            find_unbounded_caches(
                "final class Holder {\n"
                "    private let cache: NSCache<NSString, NSData> = {\n"
                "        if flag {\n"
                "            let a = NSCache<NSString, NSData>()\n"
                "            a.countLimit = 64\n"
                "            return a\n"
                "        }\n"
                "        let b = NSCache<NSString, NSData>()\n"
                "        b.totalCostLimit = 1024\n"
                "        return b\n"
                "    }()\n"
                "}\n"
            ),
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

        # Static computed property allocates on every read and must fail
        imm, _ = find_pattern_hits("static var date: DateFormatter { DateFormatter() }\n")
        self.assertEqual(imm, [("formatter-instance", 1)])

        # Instance property immediately following a static let must NOT inherit the static context
        imm, _ = find_pattern_hits(
            "private static let x = 1\n"
            "let df = DateFormatter()\n"
        )
        self.assertEqual(imm, [("formatter-instance", 2)])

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

        imm, _ = find_pattern_hits("defaults.synchronize()")
        self.assertEqual(imm, [("defaults-synchronize", 1)])

        # Cloud KVS `store.synchronize()` is NOT UserDefaults
        imm, _ = find_pattern_hits("_ = store.synchronize()\n_ = storage.synchronize()")
        self.assertEqual(imm, [])

    def test_timeline_animation(self):
        imm, _ = find_pattern_hits("TimelineView(.animation) { _ in }")
        self.assertEqual(imm, [("unpaused-animation", 1)])

        imm, _ = find_pattern_hits("TimelineView(.animation(minimumInterval: 1 / 30)) { _ in }")
        self.assertEqual(imm, [("unpaused-animation", 1)])

        # Multiline and nested-paren forms without paused: must fail
        imm, _ = find_pattern_hits(
            "TimelineView(.animation(\n"
            "    minimumInterval: max(0.05, interval)\n"
            ")) { _ in }\n"
        )
        self.assertEqual(imm, [("unpaused-animation", 1)])

        imm, _ = find_pattern_hits(
            "TimelineView(.animation(\n"
            "    minimumInterval: max(0.05, interval),\n"
            "    paused: isHidden\n"
            ")) { _ in }\n"
        )
        self.assertEqual(imm, [])

        imm, _ = find_pattern_hits("TimelineView(.animation(minimumInterval: 1 / 60, paused: isHidden)) { _ in }")
        self.assertEqual(imm, [])

        # Ternary operand named `paused` is NOT a `paused:` parameter label
        imm, _ = find_pattern_hits("TimelineView(.animation(minimumInterval: active ? paused : interval)) { _ in }")
        self.assertEqual(imm, [("unpaused-animation", 1)])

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
            'let raw = #"ISO8601DateFormatter() \\(DateFormatter())"#\n'
        )
        imm, rat = find_pattern_hits(src)
        self.assertEqual(imm, [])
        self.assertEqual(rat, [])

        # Executable Swift code inside string interpolations MUST still be inspected
        interp_src = (
            'func render() -> String {\n'
            '    let a = "now=\\(DateFormatter().string(from: Date()))"\n'
            '    let b = #"raw=\\#(ISO8601DateFormatter().string(from: Date()))"#\n'
            '    return a + b\n'
            '}\n'
        )
        imm, _ = find_pattern_hits(interp_src)
        self.assertEqual(imm, [("formatter-instance", 2), ("formatter-instance", 3)])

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
