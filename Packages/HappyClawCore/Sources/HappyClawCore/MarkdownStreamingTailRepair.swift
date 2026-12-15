import Foundation

/// Repairs unfinished inline Markdown syntax at the trailing edge of an actively streaming block
/// (`**bold`, `~~strike`, `` `code ``, `[label](https://...`, `![alt](path...`) so text does not
/// flash raw markers and jump line wraps when the closing characters arrive. Only used for the
/// open block while streaming; settled replies always render the exact persisted text.
public enum MarkdownStreamingTailRepair {
    private static let partialImageRegex = try? NSRegularExpression(
        pattern: #"(^|[^\\])!\[[^\]\[`\n]*(?:\](?:\([^()\s`]*)?)?$"#
    )
    private static let partialLinkRegex = try? NSRegularExpression(
        pattern: #"(^|[^!\\])\[([^\]\[`\n]*)\]\([^()\s`]*$"#
    )

    public static func repair(_ raw: String) -> String {
        guard !raw.isEmpty, !raw.hasSuffix("\n") else { return raw }
        guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return raw }

        // 1. Scan the full block for inline code spans (CommonMark allows code spans across soft
        //    newlines). If the block ends inside an unclosed 1- or 2-backtick span, close it cleanly
        //    (leaving triple+ backtick fences untouched) and skip emphasis/link repair.
        if let codeRepaired = repairUnclosedInlineCode(raw) {
            return codeRepaired
        }

        // 2. Hide half-typed trailing image `![alt](partial` and reveal link label for
        //    `[label](partial` on the trailing line (skipping escaped openers).
        var text = raw
        if text.contains("![") || text.contains("](") {
            let lineStart = text.lastIndex(of: "\n").map { text.index(after: $0) } ?? text.startIndex
            var tail = String(text[lineStart...])
            if let imgRe = partialImageRegex {
                let range = NSRange(tail.startIndex..., in: tail)
                tail = imgRe.stringByReplacingMatches(in: tail, range: range, withTemplate: "$1")
            }
            if let linkRe = partialLinkRegex {
                let range = NSRange(tail.startIndex..., in: tail)
                tail = linkRe.stringByReplacingMatches(in: tail, range: range, withTemplate: "$1$2")
            }
            text = String(text[..<lineStart]) + tail
        }

        // 3. Balance trailing `**` and `~~` across the full block with a single LIFO stack so
        //    cross-soft-newline spans stay intact and nested delimiters close in reverse order.
        return balanceTrailingEmphasis(text)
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
                    if canClose, let matchIdx = stack.lastIndex(where: { $0.char == ch }) {
                        stack.removeSubrange(matchIdx...)
                    } else if canOpen {
                        stack.append(OpenDelimiter(char: ch, marker: String(repeating: ch, count: 2), startIndex: i))
                    }
                } else if runLen == 1, runEnd == n, i > 0, !chars[i - 1].isWhitespace,
                          let top = stack.last, top.char == ch {
                    // Half-typed closing marker (`**粗体*` / `~~删~`) at the very end: complete it.
                    chars.append(ch)
                    stack.removeLast()
                    completedHalfCloser = true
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
        while let last = stack.last, last.startIndex + 2 == chars.count {
            chars.removeSubrange(last.startIndex...)
            stack.removeLast()
        }

        guard let innermost = stack.last else {
            return completedHalfCloser || chars.count != n ? String(chars) : text
        }

        // Close remaining open delimiters in LIFO order before any trailing whitespace, provided
        // the innermost opener actually wraps visible non-delimiter content.
        let innermostBodyStart = innermost.startIndex + 2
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
