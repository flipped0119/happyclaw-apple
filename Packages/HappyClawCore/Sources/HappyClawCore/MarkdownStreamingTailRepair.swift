import Foundation

/// Repairs unfinished inline Markdown syntax at the trailing edge of an actively streaming block
/// (`**bold`, `~~strike`, `` `code ``, `[label](https://...`, `![alt](path...`) so text does not
/// flash raw markers and jump line wraps when the closing characters arrive. Only used for the
/// open block while streaming; settled replies always render the exact persisted text.
public enum MarkdownStreamingTailRepair {
    public static func repair(_ raw: String) -> String {
        guard !raw.isEmpty, !raw.hasSuffix("\n") else { return raw }
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return raw }

        // 0. Stabilize a half-typed GFM table separator line (e.g. `| A | B |\n| --- | -`)
        //    so raw partial separator dashes do not flash before snapping into a parsed table.
        if let tableRepaired = repairTrailingPartialTableSeparator(raw) {
            return tableRepaired
        }

        // 1. Scan the full block for inline code spans (CommonMark allows code spans across soft
        //    newlines). If the block ends inside an unclosed 1- or 2-backtick span, close it cleanly
        //    (leaving triple+ backtick fences untouched) and skip emphasis/link repair.
        if let codeRepaired = repairUnclosedInlineCode(raw) {
            return codeRepaired
        }

        // 2. Stabilize unfinished trailing Markdown images (`![alt](partial`, `![alt`), links
        //    (`[label](partial`, `[label](url_(nested`, `[label](url "title`, `[label]`, `[partial`),
        //    and angle-bracket autolinks (`<https://partial`) on the trailing line outside inline code.
        let linkRepaired = repairTrailingUnclosedLinksAndImages(raw)

        // 3. Stabilize unclosed trailing inline/block math (`$x + y`, `\(x^2`, `$$x^2`, `\[x^2`)
        //    outside inline code while keeping currency (`$100`) and escaped prose (`\[未完`) verbatim.
        let text = repairTrailingUnclosedMath(linkRepaired)

        // 4. Balance trailing `**`, `*`, and `~~` across the full block with a single LIFO stack so
        //    cross-soft-newline spans stay intact and nested delimiters close in reverse order.
        return balanceTrailingEmphasis(text)
    }

    /// Holds back an incomplete second-line GFM table separator (e.g. `| A | B |\n| ---` or
    /// `A | B\n--- | :-`) until the separator matches the header column count and snaps into a table.
    private static func repairTrailingPartialTableSeparator(_ text: String) -> String? {
        guard text.contains("|"), let lastNewline = text.lastIndex(of: "\n") else { return nil }
        let headerPart = text[..<lastNewline]
        // Only applies to a 2-line candidate (header + unfinished separator line).
        guard !headerPart.contains("\n") else { return nil }
        let headerTrimmed = headerPart.trimmingCharacters(in: .whitespaces)
        guard headerTrimmed.contains("|") else { return nil }
        let tailLine = text[text.index(after: lastNewline)...].trimmingCharacters(in: .whitespaces)
        guard !tailLine.isEmpty else { return nil }
        // Every character of an unfinished separator line is one of `|`, `-`, `:`, space, or tab,
        // and it contains at least one `-` or `|` (not plain prose).
        guard tailLine.allSatisfy({ $0 == "|" || $0 == "-" || $0 == ":" || $0 == " " || $0 == "\t" }),
              tailLine.contains("|") || tailLine.contains("-") else {
            return nil
        }
        return String(headerPart)
    }

    /// Closes unclosed trailing `$...`, `\(...`, `$$...`, or `\[...` math spans outside inline code.
    private static func repairTrailingUnclosedMath(_ text: String) -> String {
        guard text.contains("$") || text.contains("\\(") || text.contains("\\[") else { return text }
        let chars = Array(text)
        let n = chars.count
        var i = 0

        enum MathOpener {
            case inlineDollar(start: Int)
            case blockDollar(start: Int)
            case inlineParen(start: Int)
            case blockBracket(start: Int)
        }

        var open: MathOpener?

        while i < n {
            let ch = chars[i]
            // Skip balanced inline code spans when outside math.
            if open == nil, ch == "`" {
                var runEnd = i
                while runEnd < n, chars[runEnd] == "`" { runEnd += 1 }
                let len = runEnd - i
                var scan = runEnd
                var closeEnd: Int?
                while scan < n {
                    if chars[scan] == "`" {
                        var end = scan
                        while end < n, chars[end] == "`" { end += 1 }
                        if end - scan == len { closeEnd = end; break }
                        scan = end
                    } else {
                        scan += 1
                    }
                }
                i = closeEnd ?? runEnd
                continue
            }

            if ch == "\\", i + 1 < n {
                let next = chars[i + 1]
                if open == nil {
                    if next == "(" {
                        open = .inlineParen(start: i)
                        i += 2
                        continue
                    } else if next == "[" {
                        open = .blockBracket(start: i)
                        i += 2
                        continue
                    }
                } else {
                    switch open {
                    case .inlineParen where next == ")":
                        open = nil
                        i += 2
                        continue
                    case .blockBracket where next == "]":
                        open = nil
                        i += 2
                        continue
                    default:
                        break
                    }
                }
                i += 2
                continue
            }

            if ch == "$" {
                let isDouble = i + 1 < n && chars[i + 1] == "$"
                switch open {
                case nil:
                    if isDouble {
                        open = .blockDollar(start: i)
                        i += 2
                    } else {
                        let prevOK = i == 0 || !chars[i - 1].isNumber
                        let nextOK = i + 1 < n && !chars[i + 1].isWhitespace && chars[i + 1] != "$"
                        if prevOK && nextOK {
                            open = .inlineDollar(start: i)
                        }
                        i += 1
                    }
                case .blockDollar:
                    if isDouble {
                        open = nil
                        i += 2
                    } else {
                        i += 1
                    }
                case .inlineDollar:
                    if !isDouble, i > 0, !chars[i - 1].isWhitespace, (i + 1 == n || !chars[i + 1].isNumber) {
                        open = nil
                    }
                    i += isDouble ? 2 : 1
                case .inlineParen, .blockBracket:
                    i += 1
                }
                continue
            }

            // Inline `$` does not span across newlines.
            if ch == "\n", case .inlineDollar = open {
                open = nil
            }
            i += 1
        }

        guard let open else { return text }

        switch open {
        case .inlineDollar(let start):
            let bodyStart = start + 1
            guard bodyStart < n else { return text }
            let body = String(chars[bodyStart..<n])
            let trimmedBody = body.trimmingCharacters(in: .whitespaces)
            guard !trimmedBody.isEmpty, looksLikeStreamingMathExpression(trimmedBody) else { return text }
            let trailingWS = body.reversed().prefix(while: { $0 == " " || $0 == "\t" }).count
            let cut = n - trailingWS
            return String(chars[..<cut]) + "$" + String(chars[cut..<n])

        case .blockDollar(let start):
            let bodyStart = start + 2
            if bodyStart == n { return String(chars[..<start]) }
            let body = String(chars[bodyStart..<n])
            let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedBody.isEmpty else { return String(chars[..<start]) }
            let trailingWS = body.reversed().prefix(while: \.isWhitespace).count
            let cut = n - trailingWS
            return String(chars[..<cut]) + "$$" + String(chars[cut..<n])

        case .inlineParen(let start):
            let bodyStart = start + 2
            guard bodyStart < n else { return text }
            let body = String(chars[bodyStart..<n])
            let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedBody.isEmpty, !HCTeXProseGuard.isProse(trimmedBody) else { return text }
            let trailingWS = body.reversed().prefix(while: \.isWhitespace).count
            let cut = n - trailingWS
            return String(chars[..<cut]) + "\\)" + String(chars[cut..<n])

        case .blockBracket(let start):
            let bodyStart = start + 2
            guard bodyStart < n else { return text }
            let body = String(chars[bodyStart..<n])
            let trimmedBody = body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedBody.isEmpty, !HCTeXProseGuard.isProse(trimmedBody) else { return text }
            let trailingWS = body.reversed().prefix(while: \.isWhitespace).count
            let cut = n - trailingWS
            return String(chars[..<cut]) + "\\]" + String(chars[cut..<n])
        }
    }

    /// Distinguishes an incomplete inline `$x + y` formula from currency amounts like `$100` or `$12.50`.
    private static func looksLikeStreamingMathExpression(_ body: String) -> Bool {
        // Pure currency numbers (`100`, `12.50`, `1,000`, `100k`, `50 USD`) must never close as math.
        if let first = body.first, first.isNumber {
            let hasTeXOrOperator = body.contains { ch in
                ch == "\\" || ch == "^" || ch == "_" || ch == "=" || ch == "+" || ch == "{" || ch == "}"
            }
            return hasTeXOrOperator
        }
        return body.contains { ch in
            ch.isLetter || ch == "\\" || ch == "^" || ch == "_" || ch == "=" || ch == "+"
                || ch == "-" || ch == "*" || ch == "/" || ch == "{" || ch == "}" || ch == "("
        }
    }

    /// Holds back unfinished trailing links/images/autolinks on the last line of a streaming block
    /// so partially received URLs or brackets render as plain text instead of flickering links or
    /// jumping line wraps while tokens arrive.
    private static func repairTrailingUnclosedLinksAndImages(_ text: String) -> String {
        guard text.contains("[") || text.contains("<") else { return text }
        let chars = Array(text)
        let n = chars.count
        let lineStart = chars.lastIndex(of: "\n").map { $0 + 1 } ?? 0
        var i = 0

        while i < n {
            let ch = chars[i]
            if ch == "\\", i + 1 < n {
                i += 2
                continue
            }
            if ch == "`" {
                var runEnd = i
                while runEnd < n, chars[runEnd] == "`" { runEnd += 1 }
                let len = runEnd - i
                var scan = runEnd
                var closeEnd: Int?
                while scan < n {
                    if chars[scan] == "`" {
                        var end = scan
                        while end < n, chars[end] == "`" { end += 1 }
                        if end - scan == len { closeEnd = end; break }
                        scan = end
                    } else {
                        scan += 1
                    }
                }
                i = closeEnd ?? runEnd
                continue
            }

            if i < lineStart {
                i += 1
                continue
            }

            // Unclosed angle-bracket autolink at the trailing edge (`<h`, `<https://exam`),
            // gated on a leading word boundary so generics like `List<H` or `x<h` never flicker.
            if ch == "<", canStartStreamingAutolink(at: i, lineStart: lineStart, in: chars) {
                let tailSlice = chars[(i + 1)..<n]
                if !tailSlice.contains(">"), !tailSlice.contains(where: \.isWhitespace) {
                    let body = String(tailSlice).lowercased()
                    if !body.isEmpty, isPartialHTTPAutolink(body) {
                        return String(chars[..<i])
                    }
                }
                i += 1
                continue
            }

            let isImage = ch == "!" && i + 1 < n && chars[i + 1] == "["
            if isImage || ch == "[" {
                let bracketStart = isImage ? i + 1 : i
                var scan = bracketStart + 1
                var closeBracket: Int?
                var nestedDepth = 0

                while scan < n {
                    let c = chars[scan]
                    if c == "\\", scan + 1 < n {
                        scan += 2
                        continue
                    }
                    if c == "`" {
                        var runEnd = scan
                        while runEnd < n, chars[runEnd] == "`" { runEnd += 1 }
                        let len = runEnd - scan
                        var codeScan = runEnd
                        var codeClose: Int?
                        while codeScan < n {
                            if chars[codeScan] == "`" {
                                var end = codeScan
                                while end < n, chars[end] == "`" { end += 1 }
                                if end - codeScan == len { codeClose = end; break }
                                codeScan = end
                            } else {
                                codeScan += 1
                            }
                        }
                        scan = codeClose ?? runEnd
                        continue
                    }
                    if c == "[" {
                        nestedDepth += 1
                    } else if c == "]" {
                        if nestedDepth == 0 {
                            closeBracket = scan
                            break
                        }
                        nestedDepth -= 1
                    }
                    scan += 1
                }

                if let closeBracket {
                    let label = String(chars[(bracketStart + 1)..<closeBracket])
                    if closeBracket + 1 < n, chars[closeBracket + 1] == "(" {
                        // Scan for matching `)` respecting balanced nested parens, `<...>` destinations,
                        // and CommonMark link titles (`"..."` / `'...'` only after separating whitespace).
                        var k = closeBracket + 2
                        var parenDepth = 1
                        var inAngleDestination = false
                        var inDoubleQuote = false
                        var inSingleQuote = false
                        var seenNonWhitespaceInDest = false
                        var prevWasWhitespace = false
                        while k < n, parenDepth > 0 {
                            let c = chars[k]
                            if c == "\\", k + 1 < n {
                                k += 2
                                prevWasWhitespace = false
                                seenNonWhitespaceInDest = true
                                continue
                            }
                            if inAngleDestination {
                                if c == ">" { inAngleDestination = false }
                                k += 1
                                prevWasWhitespace = false
                                continue
                            }
                            if inDoubleQuote {
                                if c == "\"" { inDoubleQuote = false }
                                k += 1
                                prevWasWhitespace = false
                                continue
                            }
                            if inSingleQuote {
                                if c == "'" { inSingleQuote = false }
                                k += 1
                                prevWasWhitespace = false
                                continue
                            }
                            if c == "<", !seenNonWhitespaceInDest {
                                inAngleDestination = true
                                seenNonWhitespaceInDest = true
                                prevWasWhitespace = false
                            } else if c == "\"", seenNonWhitespaceInDest, prevWasWhitespace {
                                inDoubleQuote = true
                                prevWasWhitespace = false
                            } else if c == "'", seenNonWhitespaceInDest, prevWasWhitespace {
                                inSingleQuote = true
                                prevWasWhitespace = false
                            } else if c == "(" {
                                parenDepth += 1
                                seenNonWhitespaceInDest = true
                                prevWasWhitespace = false
                            } else if c == ")" {
                                parenDepth -= 1
                                if parenDepth == 0 {
                                    k += 1
                                    break
                                }
                                prevWasWhitespace = false
                            } else {
                                if c.isWhitespace {
                                    prevWasWhitespace = true
                                } else {
                                    seenNonWhitespaceInDest = true
                                    prevWasWhitespace = false
                                }
                            }
                            k += 1
                        }
                        if parenDepth == 0 {
                            // Closed `[label](url)` or `![alt](src)` — keep intact and continue scanning.
                            i = k
                            continue
                        }
                        // Unclosed `[label](partial...` or `![alt](partial...` at trailing edge.
                        return isImage ? String(chars[..<i]) : String(chars[..<i]) + label
                    } else if closeBracket + 1 == n {
                        // Line ends right on `]`: may be about to receive `(url)` on the next token.
                        if isImage {
                            return String(chars[..<i])
                        }
                        if canStartStreamingLink(at: i, lineStart: lineStart, in: chars),
                           !isTaskCheckboxLabel(label), !label.isEmpty {
                            return String(chars[..<i]) + label
                        }
                        return text
                    } else {
                        i = closeBracket + 1
                        continue
                    }
                } else {
                    // No closing `]` before end of line: `![partial` or `[partial`.
                    if isImage {
                        return String(chars[..<i])
                    }
                    if canStartStreamingLink(at: i, lineStart: lineStart, in: chars) {
                        let label = String(chars[(bracketStart + 1)..<n])
                        return label.isEmpty ? String(chars[..<i]) : String(chars[..<i]) + label
                    }
                    i += 1
                    continue
                }
            }

            i += 1
        }

        return text
    }

    private static func canStartStreamingAutolink(at index: Int, lineStart: Int, in chars: [Character]) -> Bool {
        guard index > lineStart else { return true }
        let prev = chars[index - 1]
        if prev == "\\" { return false }
        if prev.isASCII && (prev.isLetter || prev.isNumber || prev == "_" || prev == ">" || prev == ")" || prev == "]") {
            return false
        }
        return true
    }

    private static func isPartialHTTPAutolink(_ body: String) -> Bool {
        if "https://".hasPrefix(body) || "http://".hasPrefix(body) {
            return true
        }
        return body.hasPrefix("https://") || body.hasPrefix("http://")
    }

    private static func isTaskCheckboxLabel(_ label: String) -> Bool {
        label == " " || label == "x" || label == "X"
    }

    private static func canStartStreamingLink(at index: Int, lineStart: Int, in chars: [Character]) -> Bool {
        // Never interfere with task list checkboxes (`- [ ]`, `* [x`, `+ [`).
        var prefixStart = lineStart
        while prefixStart < index, chars[prefixStart] == " " || chars[prefixStart] == "\t" {
            prefixStart += 1
        }
        if index - prefixStart == 2 {
            let marker = chars[prefixStart]
            let sep = chars[prefixStart + 1]
            if (marker == "-" || marker == "*" || marker == "+" || marker == "•"), (sep == " " || sep == "\t") {
                return false
            }
        }
        guard index > lineStart else { return true }
        let prev = chars[index - 1]
        if prev == "\\" || prev == "!" { return false }
        // Protect code-style indexing like `arr[0`, `dict["k`, `foo()[0`, `obj.prop[i`.
        if prev.isASCII && (prev.isLetter || prev.isNumber || prev == "_" || prev == "]" || prev == ")" || prev == ".") {
            return false
        }
        return true
    }

    /// Returns a repaired string if `text` ends inside an unclosed inline code span (`nil` when
    /// all inline code spans in `text` are balanced).
    private static func repairUnclosedInlineCode(_ text: String) -> String? {
        guard text.contains("`") else { return nil }
        let chars = Array(text)
        let n = chars.count
        var i = 0
        while i < n {
            if chars[i] == "\\", i + 1 < n { i += 2; continue }
            if chars[i] == "`" {
                var runEnd = i
                while runEnd < n, chars[runEnd] == "`" { runEnd += 1 }
                let len = runEnd - i
                var scan = runEnd
                var closed = false
                while scan < n {
                    if chars[scan] == "`" {
                        var end = scan
                        while end < n, chars[end] == "`" { end += 1 }
                        if end - scan == len { closed = true; i = end; break }
                        scan = end
                    } else {
                        scan += 1
                    }
                }
                if !closed {
                    // Leave triple+ backticks (code fences) untouched, still signaling code state.
                    guard len <= 2 else { return text }
                    // Dangling opener at the very end (`代码 \``): hide until code chars arrive.
                    if runEnd == n {
                        return String(chars[..<i])
                    }
                    // Half-typed double-backtick closer (`` ``code` ``): append the missing tick.
                    if len == 2, chars[n - 1] == "`", n - 1 > runEnd {
                        return text + "`"
                    }
                    return text + String(repeating: "`", count: len)
                }
                continue
            }
            i += 1
        }
        return nil
    }

    private struct OpenDelimiter {
        let char: Character
        let marker: String
        let startIndex: Int
        var length: Int { marker.count }
    }

    private static func balanceTrailingEmphasis(_ text: String) -> String {
        guard text.contains("*") || text.contains("~") else { return text }
        var chars = Array(text)
        let n = chars.count
        var stack: [OpenDelimiter] = []
        var i = 0
        var completedHalfCloser = false

        while i < n {
            let ch = chars[i]
            if ch == "\\", i + 1 < n { i += 2; continue }
            // Skip balanced inline code spans (already verified balanced in step 1).
            if ch == "`" {
                var runEnd = i
                while runEnd < n, chars[runEnd] == "`" { runEnd += 1 }
                let len = runEnd - i
                var scan = runEnd
                var closeEnd: Int?
                while scan < n {
                    if chars[scan] == "`" {
                        var end = scan
                        while end < n, chars[end] == "`" { end += 1 }
                        if end - scan == len { closeEnd = end; break }
                        scan = end
                    } else {
                        scan += 1
                    }
                }
                i = closeEnd ?? runEnd
                continue
            }
            if ch == "*" || ch == "~" {
                var runEnd = i
                while runEnd < n, chars[runEnd] == ch { runEnd += 1 }
                let runLen = runEnd - i
                if runLen == 2 {
                    let canClose = i > 0 && !chars[i - 1].isWhitespace
                    let canOpen = runEnd == n || !chars[runEnd].isWhitespace
                    if canClose, let matchIdx = stack.lastIndex(where: { $0.char == ch && $0.length == 2 }) {
                        stack.removeSubrange(matchIdx...)
                    } else if canOpen {
                        stack.append(OpenDelimiter(char: ch, marker: String(repeating: ch, count: 2), startIndex: i))
                    }
                } else if runLen == 1 {
                    let canClose = i > 0 && !chars[i - 1].isWhitespace
                    if runEnd == n, canClose, let top = stack.last, top.char == ch, top.length == 2 {
                        // Half-typed closing marker (`**粗体*` / `~~删~`) at the very end: complete it.
                        chars.append(ch)
                        stack.removeLast()
                        completedHalfCloser = true
                    } else if ch == "*" {
                        // Single `*` italic delimiter: close matching `*`, or open when adjacent to
                        // non-whitespace content, not preceded by an escaped `\*`, and not glued
                        // inside an ASCII identifier/number (`2*3`, `a*b`).
                        let afterEscapedStar = i >= 2 && chars[i - 2] == "\\" && chars[i - 1] == "*"
                        let canOpenSingle = !afterEscapedStar
                            && runEnd < n
                            && !chars[runEnd].isWhitespace
                            && (i == 0 || !(chars[i - 1].isASCII && (chars[i - 1].isLetter || chars[i - 1].isNumber)))
                        if canClose, let matchIdx = stack.lastIndex(where: { $0.char == "*" && $0.length == 1 }) {
                            stack.removeSubrange(matchIdx...)
                        } else if canOpenSingle {
                            stack.append(OpenDelimiter(char: "*", marker: "*", startIndex: i))
                        }
                    }
                } else if runLen >= 3 {
                    // Ambiguous triple run (`***`): leave untouched without corrupting surrounding spans.
                    if stack.contains(where: { $0.char == ch }) {
                        return text
                    }
                }
                i = runEnd
                continue
            }
            i += 1
        }

        // Strip any dangling empty openers at the very end (e.g. `这是 **` or `这是 **~~`).
        while let last = stack.last, last.startIndex + last.length == chars.count {
            chars.removeSubrange(last.startIndex...)
            stack.removeLast()
        }

        guard let innermost = stack.last else {
            return completedHalfCloser || chars.count != n ? String(chars) : text
        }

        // Close remaining open delimiters in LIFO order before any trailing whitespace, provided
        // the innermost opener actually wraps visible non-delimiter content.
        let innermostBodyStart = innermost.startIndex + innermost.length
        let trailingSpaceCount = chars[innermostBodyStart...].reversed().prefix(while: \.isWhitespace).count
        let contentEnd = chars.count - trailingSpaceCount
        guard contentEnd > innermostBodyStart,
              chars[innermostBodyStart..<contentEnd].contains(where: { !$0.isWhitespace && $0 != innermost.char }) else {
            return completedHalfCloser || chars.count != n ? String(chars) : text
        }

        let closing = stack.reversed().map(\.marker).joined()
        let prefix = String(chars[..<contentEnd])
        let suffix = String(chars[contentEnd...])
        return prefix + closing + suffix
    }
}
