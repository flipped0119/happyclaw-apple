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


if __name__ == "__main__":
    main()
