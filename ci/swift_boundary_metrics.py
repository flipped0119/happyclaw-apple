"""Read production Swift paths on stdin, check boundaries and emit baseline metrics."""
from pathlib import Path
import re
import sys


TOKEN = re.compile(r'//[^\n]*|/\*|(#*)("""|")|(#+)/')
COMMENT = re.compile(r'/\*|\*/')
INTERPOLATION = re.compile(r'[()]|' + TOKEN.pattern)


def literal_end(text, token):
    """Skip comments, extended regexes and strings with nested interpolations."""
    pos = token.end()
    if token[0].startswith("//"):
        return pos
    if token[0] == "/*":
        depth = 1
        for match in COMMENT.finditer(text, pos):
            depth += 1 if match[0] == "/*" else -1
            if not depth:
                return match.end()
        raise ValueError("unclosed block comment")

    hashes, quote, regex_hashes = token.groups()
    if regex_hashes:
        end = "/" + regex_hashes
        close = text.find(end, pos)
        if close == -1:
            raise ValueError("unclosed extended regex literal")
        return close + len(end)

    escape = "\\" + hashes
    end = quote + hashes
    while pos < len(text):
        if text.startswith(end, pos):
            return pos + len(end)
        if quote == '"' and text[pos] == "\n":
            raise ValueError("unclosed string literal")
        if not text.startswith(escape, pos):
            pos += 1
            continue
        pos += len(escape)
        if text.startswith("(", pos):
            depth = 1
            pos += 1
            while depth:
                nested = INTERPOLATION.search(text, pos)
                if not nested:
                    raise ValueError("unclosed string interpolation")
                if nested[0] in ("(", ")"):
                    depth += 1 if nested[0] == "(" else -1
                    pos = nested.end()
                else:
                    pos = literal_end(text, nested)
        else:
            pos += 1
    raise ValueError("unclosed string literal")


def code_only(text):
    parts = []
    pos = 0
    while True:
        token = TOKEN.search(text, pos)
        if not token:
            return "".join(parts) + text[pos:]
        parts.append(text[pos:token.start()])
        pos = literal_end(text, token)
        parts.append(" " + "\n" * text.count("\n", token.start(), pos))


DECL = re.compile(r"\b(?:(extension)\s+(?:[A-Za-z_]\w*\s*\.\s*)?(AppStore|HCSharedAppData)|"
                  r"(?:class|struct|actor|enum)\s+(HCSharedAppData))\b(?!\s*\.)[^{};]*\{")
UI = re.compile(r"^\s*#(?:else)?if\b.*\bcanImport\s*\(\s*(?:UIKit|AppKit)\b(?:\s*\.[A-Za-z_]\w*)*\s*(?:,|\))")
CALL = re.compile(r"\bJSONSerialization\s*\.\s*data\s*\(\s*withJSONObject\s*:\s*")
ENV_APPSTORE = re.compile(r"@Environment\s*\(\s*(?:HappyClawFeatures\s*\.\s*)?AppStore\s*\.\s*self\s*\)")
ROW_FILE = re.compile(r"Row(?:s|View|Views)?(?:\+[^/]+)?\.swift$")
ROW_DECL = re.compile(r"\b(?:struct|extension)\s+(?:[A-Za-z_]\w*\s*\.\s*)?[A-Za-z_]\w*Row(?:View)?\b(?!\s*\.)[^{};]*\{")
OPEN_URL_ENV = re.compile(r"\.\s*environment\s*\(\s*\\\s*\.\s*openURL\b")
VALID = re.compile(r"\b(guard|if)\s+(?:([^{};]*?)(?:,|&&)\s*)?"
                   r"JSONSerialization\s*\.\s*isValidJSONObject\s*\(\s*([\w.]+)\s*\)")
IMMEDIATE_CALL_PREFIX = re.compile(
    r"(?:(?:return|(?:(?:guard|if)\s+)?(?:let|var)\s+[A-Za-z_]\w*(?:\s*:\s*[^=\n]+)?\s*=)\s*)?"
    r"(?:try[?!]?(?:\s+|$))?(?:await(?:\s+|$))?"
)

# Design System static guards (FLP-515)
PP_DIRECTIVE = re.compile(r"^\s*#(if|elseif|else|endif)\b(.*)$")
PP_COND_TOKEN = re.compile(
    r"&&|\|\||!|\(|\)|canImport\s*\([^)]*\)|os\s*\([^)]*\)|[A-Za-z_]\w*(?:\s*\([^)]*\))?"
)
UIKIT_SPLIT_INST = re.compile(
    r"(?:\b(struct|class|actor|enum|protocol|typealias|extension)\s+)?"
    r"(?<![.\w])(?:(?:SwiftUI\s*\.\s*)?NavigationSplitView\s*(?:<[^>\n]+>\s*)?(?:\.\s*self\s*)?(?:\.\s*init\s*)?[({]"
    r"|(?:UIKit\s*\.\s*)?UISplitViewController(?:\s*\.\s*self)?\s*(?:\.\s*init\s*)?\()"
)
UIKIT_SPLIT_INFERRED_ASSIGN = re.compile(
    r":\s*(?:(?:UIKit\s*\.\s*)?UISplitViewController|(?:SwiftUI\s*\.\s*)?NavigationSplitView(?:\s*<[^>\n]+>)?)(?!\s*\.)\s*[?!]?\s*=\s*(\.\s*init\s*\()"
)
UIKIT_SPLIT_INFERRED_BODY = re.compile(
    r"(?:->|\bvar\s+[A-Za-z_]\w*\s*:)\s*(?:(?:UIKit\s*\.\s*)?UISplitViewController|(?:SwiftUI\s*\.\s*)?NavigationSplitView(?:\s*<[^>\n]+>)?)(?!\s*\.)\s*[?!]?\s*(?:async\s+)?(?:throws\s+)?\{"
)
UIKIT_SPLIT_DOT_INIT = re.compile(r"(?:\breturn\s+|(?:^|\n)\s*)(\.\s*init\s*\()")
UIKIT_SPLIT_SUBCLASS = re.compile(
    r"\bclass\s+[A-Za-z_]\w*(?:\s*<[^>\n]+>)?\s*:\s*[^{;\n]*\b(?:UIKit\s*\.\s*)?UISplitViewController\b"
)
PLAIN_BUTTON_STYLE = re.compile(
    r"\.\s*buttonStyle\s*\(\s*(?:"
    r"\.\s*plain\b|"
    r"(?:SwiftUI\s*\.\s*)?PlainButtonStyle(?:\s*\.\s*(?:plain\b|init\s*\(\s*\))|\s*\(\s*\))"
    r")\s*\)"
)
HC_LIQUID_GLASS_CALL = re.compile(r"\.\s*hcLiquidGlass\s*\(")
BUTTON_OR_MENU = re.compile(r"(?<![.\w])(?:SwiftUI\s*\.\s*)?(Button|Menu)\b")
BUTTON_STYLE_DECL = re.compile(
    r"\b(?:struct|class|enum|extension)\s+[A-Za-z_]\w*(?:\s*<[^>{}\n]+>)?\s*:\s*[^{;]*\b(?:Primitive)?ButtonStyle\b[^{;]*\{"
)
RECURSIVE_GLASS_BUTTON_STYLE = re.compile(
    r"\.\s*buttonStyle\s*\(\s*(?:"
    r"\.\s*glass(?:Prominent)?\b|"
    r"(?:SwiftUI\s*\.\s*)?(?:Glass|GlassProminent)ButtonStyle(?:\s*\.\s*(?:glass(?:Prominent)?\b|init\s*\()|\s*\()"
    r")"
)
BLUR_RADIUS = re.compile(r"\.\s*blur\s*\(\s*radius\s*:")
RAW_SHADOW = re.compile(r"\.\s*shadow\s*\(")
HARDCODED_COLORS = r"(?:red|orange|yellow|green|mint|teal|cyan|blue|indigo|purple|pink|brown)"
EXPLICIT_PALETTE_COLOR = re.compile(
    rf"(?<!\.)\b(?:SwiftUI\s*\.\s*)?Color\s*\.\s*{HARDCODED_COLORS}\b"
)
COLOR_BEARING_MODIFIER = re.compile(
    r"\.\s*(?:foregroundStyle|foregroundColor|tint|background|fill|stroke|strokeBorder|listRowBackground)\s*\("
)
SHORTHAND_PALETTE_COLOR = re.compile(rf"(?:^|[,(:?\[])\s*\.\s*{HARDCODED_COLORS}\b")


def _eval_platform_atom(atom, target):
    compact = re.sub(r"\s+", "", atom)
    if compact.startswith("canImport(") and compact.endswith(")"):
        mod = compact[len("canImport("):-1].split(",")[0].split(".")[0]
        if target == "uikit":
            if mod == "UIKit":
                return True
            if mod == "AppKit":
                return False
        else:
            if mod == "AppKit":
                return True
            if mod == "UIKit":
                return False
        return None
    if compact.startswith("os(") and compact.endswith(")"):
        os_name = compact[len("os("):-1]
        if target == "uikit":
            if os_name == "iOS":
                return True
            if os_name in ("macOS", "watchOS", "tvOS", "visionOS", "Linux", "Windows"):
                return False
        else:
            if os_name == "macOS":
                return True
            if os_name in ("iOS", "watchOS", "tvOS", "visionOS", "Linux", "Windows"):
                return False
        return None
    return None


def _eval_platform_cond(expr, target):
    """3-valued evaluator (True/False/None) for Swift #if conditions on `uikit` or `appkit`."""
    tokens = PP_COND_TOKEN.findall(expr)
    pos = 0

    def parse_or():
        nonlocal pos
        left = parse_and()
        while pos < len(tokens) and tokens[pos] == "||":
            pos += 1
            right = parse_and()
            if left is True or right is True:
                left = True
            elif left is False and right is False:
                left = False
            else:
                left = None
        return left

    def parse_and():
        nonlocal pos
        left = parse_unary()
        while pos < len(tokens) and tokens[pos] == "&&":
            pos += 1
            right = parse_unary()
            if left is False or right is False:
                left = False
            elif left is True and right is True:
                left = True
            else:
                left = None
        return left

    def parse_unary():
        nonlocal pos
        if pos < len(tokens) and tokens[pos] == "!":
            pos += 1
            val = parse_unary()
            return None if val is None else (not val)
        if pos < len(tokens) and tokens[pos] == "(":
            pos += 1
            val = parse_or()
            if pos < len(tokens) and tokens[pos] == ")":
                pos += 1
            return val
        if pos < len(tokens):
            tok = tokens[pos]
            pos += 1
            return _eval_platform_atom(tok, target)
        return None

    return parse_or()


def _build_pp_branch_table(code):
    """Per-line (uikit_possible, appkit_possible, branch_path_dict) for conditional compilation."""
    u_stack = []
    a_stack = []
    b_stack = []
    next_block_id = 0
    table = []
    for line in code.splitlines():
        m = PP_DIRECTIVE.match(line)
        if m:
            kind, expr = m.group(1), m.group(2)
            if kind == "if":
                u_parent = u_stack[-1][2] if u_stack else True
                a_parent = a_stack[-1][2] if a_stack else True
                u_val = _eval_platform_cond(expr, "uikit")
                a_val = _eval_platform_cond(expr, "appkit")
                u_stack.append([u_parent, u_val is True, u_parent and (u_val is not False)])
                a_stack.append([a_parent, a_val is True, a_parent and (a_val is not False)])
                next_block_id += 1
                b_stack.append([next_block_id, 0])
            elif kind == "elseif" and u_stack:
                u_parent, u_taken, _ = u_stack[-1]
                a_parent, a_taken, _ = a_stack[-1]
                u_val = _eval_platform_cond(expr, "uikit")
                a_val = _eval_platform_cond(expr, "appkit")
                u_stack[-1][2] = u_parent and (not u_taken) and (u_val is not False)
                u_stack[-1][1] = u_taken or (u_val is True)
                a_stack[-1][2] = a_parent and (not a_taken) and (a_val is not False)
                a_stack[-1][1] = a_taken or (a_val is True)
                b_stack[-1][1] += 1
            elif kind == "else" and u_stack:
                u_parent, u_taken, _ = u_stack[-1]
                a_parent, a_taken, _ = a_stack[-1]
                u_stack[-1][2] = u_parent and (not u_taken)
                u_stack[-1][1] = True
                a_stack[-1][2] = a_parent and (not a_taken)
                a_stack[-1][1] = True
                b_stack[-1][1] += 1
            elif kind == "endif" and u_stack:
                u_stack.pop()
                a_stack.pop()
                b_stack.pop()
            table.append((False, False, {}))
            continue
        u_ok = u_stack[-1][2] if u_stack else True
        a_ok = a_stack[-1][2] if a_stack else True
        table.append((u_ok, a_ok, dict(b_stack)))
    return table


def _pp_can_coexist(code, table, pos_a, pos_b):
    line_a = code.count("\n", 0, pos_a)
    line_b = code.count("\n", 0, pos_b)
    if line_a >= len(table) or line_b >= len(table):
        return True
    ua, aa, ba = table[line_a]
    ub, ab, bb = table[line_b]
    if not ((ua and ub) or (aa and ab)):
        return False
    for block_id, branch_idx in ba.items():
        if block_id in bb and bb[block_id] != branch_idx:
            return False
    return True


def uikit_active_code(code):
    """Keep only lines reachable when compiling for UIKit (excludes macOS/AppKit/!UIKit branches)."""
    table = _build_pp_branch_table(code)
    lines = code.splitlines()
    return "\n".join(line if table[i][0] else "" for i, line in enumerate(lines))


def _strip_nested_non_control_flow_blocks(body):
    """Replace nested func/type/closure `{ ... }` blocks with spaces while keeping control-flow blocks."""
    out = list(body)
    pos = 0
    n = len(body)
    while pos < n:
        idx = body.find("{", pos)
        if idx == -1:
            break
        line_start = body.rfind("\n", 0, idx) + 1
        prefix = body[line_start:idx].rstrip()
        if re.search(r"\b(?:if|else|guard|switch|do|catch|for|while|repeat|defer)\b", prefix) and not re.search(
            r"\b(?:func|class|struct|enum|actor|init)\b|->|=", prefix
        ):
            pos = idx + 1
            continue
        closed = _skip_balanced(body, idx, "{", "}")
        if closed is None:
            break
        for i in range(idx, closed):
            if out[i] != "\n":
                out[i] = " "
        pos = closed
    return "".join(out)


def count_uikit_split_views(name, path, code):
    if name.startswith("Apps/macOS/") or path.name.startswith("Mac"):
        return 0
    if not name.startswith(("Packages/", "Apps/")):
        return 0
    active = uikit_active_code(code)
    inst = sum(1 for m in UIKIT_SPLIT_INST.finditer(active) if not m.group(1))
    inferred_positions = {m.start(1) for m in UIKIT_SPLIT_INFERRED_ASSIGN.finditer(active)}
    for bm in UIKIT_SPLIT_INFERRED_BODY.finditer(active):
        closed = _skip_balanced(active, bm.end() - 1, "{", "}")
        if closed is None:
            continue
        body = _strip_nested_non_control_flow_blocks(active[bm.end():closed - 1])
        for dm in UIKIT_SPLIT_DOT_INIT.finditer(body):
            inferred_positions.add(bm.end() + dm.start(1))
    sub = sum(1 for _ in UIKIT_SPLIT_SUBCLASS.finditer(active))
    return inst + len(inferred_positions) + sub


def _skip_ws_and_pp(code, pos, pp_depth=0):
    """Advance past whitespace and conditional-compilation directives.

    Returns (new_pos, new_pp_depth). When a mutually exclusive `#else`/`#elseif`
    is encountered at pp_depth == 0 (sibling of the branch where the chain began),
    skips forward to the matching `#endif` so mutually exclusive branches never
    combine into one modifier chain.
    """
    n = len(code)
    while pos < n:
        if code[pos].isspace():
            pos += 1
            continue
        line_start = code.rfind("\n", 0, pos) + 1
        if code[pos] == "#" and code[line_start:pos].strip() == "":
            nl = code.find("\n", pos)
            line_end = n if nl == -1 else nl
            m = PP_DIRECTIVE.match(code[line_start:line_end])
            pos = n if nl == -1 else nl + 1
            if not m:
                continue
            kind = m.group(1)
            if kind == "if":
                pp_depth += 1
            elif kind == "endif":
                if pp_depth > 0:
                    pp_depth -= 1
            elif kind in ("else", "elseif") and pp_depth == 0:
                # Skip mutually exclusive sibling branch(es) until matching #endif.
                skip_depth = 0
                while pos < n:
                    nl2 = code.find("\n", pos)
                    le2 = n if nl2 == -1 else nl2
                    m2 = PP_DIRECTIVE.match(code[pos:le2])
                    pos = n if nl2 == -1 else nl2 + 1
                    if not m2:
                        continue
                    k2 = m2.group(1)
                    if k2 == "if":
                        skip_depth += 1
                    elif k2 == "endif":
                        if skip_depth == 0:
                            break
                        skip_depth -= 1
            continue
        break
    return pos, pp_depth


def _skip_balanced(code, pos, open_ch, close_ch):
    n = len(code)
    if pos >= n or code[pos] != open_ch:
        return None
    depth = 1
    pos += 1
    while pos < n and depth:
        ch = code[pos]
        if ch == open_ch:
            depth += 1
        elif ch == close_ch:
            depth -= 1
        pos += 1
    return pos if depth == 0 else None


def _iter_modifier_chain(code, start):
    """Yield (dot_pos, modifier_name, snippet) for chained SwiftUI modifiers starting at `start`."""
    pos = start
    pp_depth = 0
    n = len(code)
    while True:
        pos, pp_depth = _skip_ws_and_pp(code, pos, pp_depth)
        if pos >= n or code[pos] != ".":
            break
        m = re.match(r"\.\s*([A-Za-z_]\w*)", code[pos:])
        if not m:
            break
        name = m.group(1)
        end = pos + m.end()
        arg_pos, pp_depth = _skip_ws_and_pp(code, end, pp_depth)
        if arg_pos < n and code[arg_pos] == "(":
            closed = _skip_balanced(code, arg_pos, "(", ")")
            if closed is None:
                break
            end = closed
        while True:
            cand, pp_depth = _skip_ws_and_pp(code, end, pp_depth)
            if cand < n and code[cand] == "{":
                closed = _skip_balanced(code, cand, "{", "}")
                if closed is None:
                    break
                end = closed
                continue
            lm = re.match(r"[A-Za-z_]\w*\s*:\s*\{", code[cand:])
            if lm:
                brace_pos = cand + lm.end() - 1
                closed = _skip_balanced(code, brace_pos, "{", "}")
                if closed is None:
                    break
                end = closed
                continue
            break
        yield pos, name, code[pos:end]
        pos = end


def _parenthesized_label_spans(code, paren_start, paren_end):
    """Return [(start, end)] for any `label: { ... }` closure arguments inside `(...)`."""
    spans = []
    for lm in re.finditer(r"\blabel\s*:\s*\{", code[paren_start:paren_end]):
        brace_pos = paren_start + lm.end() - 1
        closed = _skip_balanced(code, brace_pos, "{", "}")
        if closed is not None and closed <= paren_end:
            spans.append((brace_pos, closed))
    return spans


def count_plain_button_liquid_glass(code):
    """Count fake-glass (.buttonStyle(.plain) + .hcLiquidGlass) and recursive ButtonStyle(.glass)."""
    hits = set()
    pp_table = _build_pp_branch_table(code)

    # 1a. Same modifier chain: .buttonStyle(.plain) ... .hcLiquidGlass(...)
    for m in PLAIN_BUTTON_STYLE.finditer(code):
        for dot_pos, mod_name, _ in _iter_modifier_chain(code, m.end()):
            if mod_name == "hcLiquidGlass" and _pp_can_coexist(code, pp_table, m.start(), dot_pos):
                hits.add(("chain", m.start(), dot_pos))

    # 1b. Same modifier chain: .hcLiquidGlass(...) ... .buttonStyle(.plain)
    for m in HC_LIQUID_GLASS_CALL.finditer(code):
        close = _skip_balanced(code, m.end() - 1, "(", ")")
        if close is None:
            continue
        for dot_pos, mod_name, snippet in _iter_modifier_chain(code, close):
            if (
                mod_name == "buttonStyle"
                and PLAIN_BUTTON_STYLE.fullmatch(snippet.strip())
                and _pp_can_coexist(code, pp_table, m.start(), dot_pos)
            ):
                hits.add(("chain", dot_pos, m.start()))

    # 1c. Button / Menu wrapping .hcLiquidGlass inside its label (trailing or parenthesized) + .buttonStyle(.plain)
    for m in BUTTON_OR_MENU.finditer(code):
        pos, _ = _skip_ws_and_pp(code, m.end())
        if pos < len(code) and code[pos] == "<":
            closed_gen = _skip_balanced(code, pos, "<", ">")
            if closed_gen is not None:
                pos, _ = _skip_ws_and_pp(code, closed_gen)
        init_m = re.match(r"\.\s*init\b", code[pos:])
        if init_m:
            pos, _ = _skip_ws_and_pp(code, pos + init_m.end())
        paren_start = paren_end = None
        if pos < len(code) and code[pos] == "(":
            closed = _skip_balanced(code, pos, "(", ")")
            if closed is None:
                continue
            paren_start, paren_end = pos, closed
            pos = closed
        closures = []
        while True:
            cand, _ = _skip_ws_and_pp(code, pos)
            if cand < len(code) and code[cand] == "{":
                closed = _skip_balanced(code, cand, "{", "}")
                if closed is None:
                    break
                closures.append((None, cand, closed))
                pos = closed
                continue
            lm = re.match(r"([A-Za-z_]\w*)\s*:\s*\{", code[cand:])
            if lm:
                brace_pos = cand + lm.end() - 1
                closed = _skip_balanced(code, brace_pos, "{", "}")
                if closed is None:
                    break
                closures.append((lm.group(1), brace_pos, closed))
                pos = closed
                continue
            break
        paren_labels = _parenthesized_label_spans(code, paren_start, paren_end) if paren_start is not None else []
        if not closures and not paren_labels:
            continue
        plain_dots = [
            dot_pos
            for dot_pos, mod_name, snippet in _iter_modifier_chain(code, pos)
            if mod_name == "buttonStyle" and PLAIN_BUTTON_STYLE.fullmatch(snippet.strip())
        ]
        if not plain_dots:
            continue
        label_spans = paren_labels + [(s, e) for lbl, s, e in closures if lbl == "label"]
        paren_text = code[paren_start:paren_end] if paren_start is not None else ""
        if not label_spans and len(closures) == 1:
            if (m.group(1) == "Button" and re.search(r"\baction\s*:", paren_text)) or (
                m.group(1) == "Menu" and re.search(r"\bcontent\s*:", paren_text)
            ):
                label_spans = [(closures[0][1], closures[0][2])]
        for s, e in label_spans:
            for gm in HC_LIQUID_GLASS_CALL.finditer(code, s, e):
                for plain_dot in plain_dots:
                    if _pp_can_coexist(code, pp_table, gm.start(), plain_dot):
                        hits.add(("label", plain_dot, gm.start()))

    # 2. Recursive .buttonStyle(.glass) / .buttonStyle(.glassProminent) inside ButtonStyle conformance
    recursive = 0
    for decl in BUTTON_STYLE_DECL.finditer(code):
        closed = _skip_balanced(code, decl.end() - 1, "{", "}")
        if closed is None:
            continue
        body = code[decl.end():closed - 1]
        recursive += sum(1 for _ in RECURSIVE_GLASS_BUTTON_STYLE.finditer(body))

    return len(hits) + recursive


def count_hardcoded_palette_colors(code):
    positions = {m.start() for m in EXPLICIT_PALETTE_COLOR.finditer(code)}
    for mm in COLOR_BEARING_MODIFIER.finditer(code):
        close = _skip_balanced(code, mm.end() - 1, "(", ")")
        if close is None:
            continue
        args = code[mm.end():close - 1]
        for sm in SHORTHAND_PALETTE_COLOR.finditer(args):
            dot_offset = sm.group(0).rfind(".")
            positions.add(mm.end() + sm.start() + dot_offset)
    return len(positions)


def block_end(code, declaration, path):
    depth = 1
    for brace in re.finditer(r"[{}]", code[declaration.end():]):
        depth += 1 if brace[0] == "{" else -1
        if not depth:
            return declaration.end() + brace.end()
    sys.exit(f"ERROR: unmatched declaration brace in {path}")


def block_lines(code, declaration, path):
    end = block_end(code, declaration, path)
    return 1 + code.count("\n", declaration.start(), end)


def count_row_inline_openurl_env(path, code):
    matches = list(OPEN_URL_ENV.finditer(code))
    if not matches:
        return 0
    if ROW_FILE.search(path.name):
        return len(matches)
    row_spans = [
        (decl.end(), block_end(code, decl, path))
        for decl in ROW_DECL.finditer(code)
    ]
    if not row_spans:
        return 0
    return sum(
        any(start <= m.start() < end for start, end in row_spans)
        for m in matches
    )


def guarded(code, call):
    # Require the same simple operand, immediately serialized in the same condition list,
    # as the first statement of the `if` body, or as the statement immediately after `guard ... else { ... }`.
    operand = re.match(r"([\w.]+)\s*[,)]", code[call.end():])
    if not operand:
        return False
    root = operand[1].split(".")[0]
    rebind = re.compile(rf"\b(?:let|var)\s+{re.escape(root)}\b|\b{re.escape(root)}\s*=(?!=)")
    prefix = "\n".join(code[:call.start()].split("\n")[-6:])
    for check in VALID.finditer(prefix):
        if check[3] != operand[1] or "||" in (check[2] or ""):
            continue
        tail = prefix[check.end():].strip()
        if "||" in tail or rebind.search(tail):
            continue
        if tail.startswith(",") and not re.search(r"[{};]", tail):
            return True
        more_conditions = r"(?:(?:,|&&)[^{};]*)?"
        if check[1] == "if":
            match = re.fullmatch(more_conditions + r"\{([^{};]*)", tail)
            if match and IMMEDIATE_CALL_PREFIX.fullmatch(match[1].strip()):
                return True
        if check[1] == "guard":
            match = re.fullmatch(more_conditions + r"\belse\s*\{[^{}]*\}([^{};]*)", tail)
            if match and IMMEDIATE_CALL_PREFIX.fullmatch(match[1].strip()):
                return True
    return False


def owners():
    result = set()
    for line in Path("ci/appstore-ext-owners.txt").read_text().splitlines():
        if not line.strip() or line.startswith("#"):
            continue
        fields = line.split()
        if len(fields) != 2 or not re.fullmatch(r"#[1-9]\d*", fields[1]) or fields[0] in result:
            sys.exit(f"ERROR: invalid or duplicate appstore-ext-owners entry: {line}")
        result.add(fields[0])
    return result


def is_appstore_core_file(name, path):
    # Match `appstore_lines` in check_architecture_guards.sh (`Packages/*/Sources/**/AppStore*.swift`).
    return name.startswith("Packages/") and "/Sources/" in name and path.name.startswith("AppStore")


def main():
    external = shared = unguarded = env_appstore = row_openurl = 0
    uikit_splits = plain_glass = shell_blurs = feature_shadows = feature_colors = 0
    found = set()
    for line in sys.stdin:
        name = line.rstrip("\n")
        path = Path(name)
        text = path.read_text(encoding="utf-8")
        try:
            code = code_only(text)
        except ValueError as exc:
            sys.exit(f"ERROR: {name}: {exc}")
        if name.startswith(("Packages/HappyClawSession/Sources/", "Packages/HappyClawCore/Sources/")):
            for number, line in enumerate(code.splitlines(), 1):
                if UI.search(line):
                    sys.exit(f"ERROR: {name}:{number}: forbidden UI canImport directive")
        if name.startswith("Packages/HappyClawKit/Sources/"):
            unguarded += sum(not guarded(code, call) for call in CALL.finditer(code))
        env_appstore += len(ENV_APPSTORE.findall(code))
        row_openurl += count_row_inline_openurl_env(path, code)
        uikit_splits += count_uikit_split_views(name, path, code)
        plain_glass += count_plain_button_liquid_glass(code)
        if "/Shell/" in name:
            shell_blurs += len(BLUR_RADIUS.findall(code))
        if name.startswith("Packages/HappyClawFeatures/Sources/"):
            feature_shadows += len(RAW_SHADOW.findall(code))
            feature_colors += count_hardcoded_palette_colors(code)
        for decl in DECL.finditer(code):
            if decl[1] and not is_appstore_core_file(name, path):
                found.add(name)
                if decl[2] == "AppStore":
                    external += block_lines(code, decl, path)
            if (decl[2] or decl[3]) == "HCSharedAppData":
                shared += block_lines(code, decl, path)

    registered = owners()
    if found != registered:
        sys.exit(f"ERROR: ci/appstore-ext-owners.txt: unlisted {sorted(found - registered)}, "
                 f"stale {sorted(registered - found)}")
    print(f"metric appstore_external_ext_lines {external}")
    print(f"metric shared_app_data_lines {shared}")
    print(f"metric unguarded_json_serialization {unguarded}")
    print(f"metric env_appstore_views {env_appstore}")
    print(f"metric row_inline_openurl_env {row_openurl}")
    print(f"metric uikit_navigation_split_views {uikit_splits}")
    print(f"metric plain_button_liquid_glass {plain_glass}")
    print(f"metric root_shell_blur_modifiers {shell_blurs}")
    print(f"metric feature_raw_shadows {feature_shadows}")
    print(f"metric feature_hardcoded_palette_colors {feature_colors}")


if __name__ == "__main__":
    main()
