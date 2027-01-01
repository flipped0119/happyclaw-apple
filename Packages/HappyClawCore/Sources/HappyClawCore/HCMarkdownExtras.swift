import Foundation

// MARK: - Crash-Safe Regex & Fence Helpers (Internal to HappyClawCore)

enum HCMarkdownRegex {
    static func make(
        _ pattern: String,
        options: NSRegularExpression.Options = [.caseInsensitive]
    ) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: pattern, options: options)
    }

    static func replace(
        _ regex: NSRegularExpression?,
        in text: String,
        _ transform: ([String]) -> String
    ) -> String {
        guard let regex else { return text }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var cursor = 0
        for match in matches {
            let fullRange = match.range
            if fullRange.location > cursor {
                out.append(ns.substring(with: NSRange(location: cursor, length: fullRange.location - cursor)))
            }
            let groups = (0 ..< match.numberOfRanges).map { index -> String in
                let range = match.range(at: index)
                return range.location == NSNotFound ? "" : ns.substring(with: range)
            }
            out.append(transform(groups))
            cursor = fullRange.location + fullRange.length
        }
        if cursor < ns.length {
            out.append(ns.substring(from: cursor))
        }
        return out
    }

    static func normalizeLineEndings(_ text: String) -> String {
        guard text.utf8.contains(UInt8(ascii: "\r")) else { return text }
        return text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    static func openingFence(_ line: String) -> (char: Character, count: Int)? {
        let trimmed = line.drop(while: \.isWhitespace)
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let count = trimmed.prefix(while: { $0 == first }).count
        guard count >= 3 else { return nil }
        if first == "`", trimmed.dropFirst(count).contains("`") { return nil }
        return (first, count)
    }

    static func isClosingFence(_ line: String, char: Character, minCount: Int) -> Bool {
        let trimmed = line.drop(while: \.isWhitespace)
        let count = trimmed.prefix(while: { $0 == char }).count
        return count >= minCount && trimmed.dropFirst(count).allSatisfy(\.isWhitespace)
    }
}

// MARK: - GitHub Alerts (`> [!NOTE]` ... `> [!CAUTION]`)

public enum HCMarkdownAlertKind: String, Sendable, Equatable, Hashable, CaseIterable {
    case note = "NOTE"
    case tip = "TIP"
    case important = "IMPORTANT"
    case warning = "WARNING"
    case caution = "CAUTION"

    public init?(marker: String) {
        self.init(rawValue: marker.trimmingCharacters(in: .whitespacesAndNewlines).uppercased())
    }

    public var displayTitle: String {
        switch self {
        case .note: "说明"
        case .tip: "提示"
        case .important: "重要"
        case .warning: "警告"
        case .caution: "注意"
        }
    }
}

public enum HCMarkdownAlerts {
    private static let headerRegex = HCMarkdownRegex.make(
        #"^[ \t]*\[!(NOTE|TIP|IMPORTANT|WARNING|CAUTION)\][ \t]*(.*)$"#
    )

    /// Recognizes the first line of a GitHub-style alert blockquote (e.g. `[!NOTE]`, `[!WARNING] text`).
    public static func parseHeader(_ firstLine: String) -> (kind: HCMarkdownAlertKind, remainder: String)? {
        guard firstLine.utf8.contains(UInt8(ascii: "[")),
              firstLine.utf8.contains(UInt8(ascii: "!")),
              let regex = headerRegex else { return nil }
        let ns = firstLine as NSString
        guard let match = regex.firstMatch(in: firstLine, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 3 else { return nil }
        let markerRange = match.range(at: 1)
        guard markerRange.location != NSNotFound,
              let kind = HCMarkdownAlertKind(marker: ns.substring(with: markerRange)) else { return nil }
        let restRange = match.range(at: 2)
        let remainder = restRange.location == NSNotFound
            ? ""
            : ns.substring(with: restRange).trimmingCharacters(in: .whitespaces)
        return (kind, remainder)
    }
}

// MARK: - Collapsible `<details><summary>...</summary>...</details>`

public enum HCMarkdownDetails {
    private static let openingLineRegex = HCMarkdownRegex.make(#"^<details(?:\s[^>]*)?>(?:.*)$"#)
    private static let detailsTagRegex = HCMarkdownRegex.make(#"</?details(?:\s[^>]*)?>"#)
    private static let openDetailsTagRegex = HCMarkdownRegex.make(#"<details(?:\s[^>]*)?>"#)
    private static let closeDetailsTagRegex = HCMarkdownRegex.make(#"</details\s*>"#)
    private static let summaryRegex = HCMarkdownRegex.make(
        #"<summary(?:\s[^>]*)?>(.*?)</summary\s*>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let unclosedSummaryRegex = HCMarkdownRegex.make(
        #"<summary(?:\s[^>]*)?>([^\n]*)"#
    )

    /// True when a trimmed line opens a `<details>` block (supports attributes like `<details open>`).
    public static func isOpeningLine(_ trimmedLine: String) -> Bool {
        guard trimmedLine.utf8.first == UInt8(ascii: "<"),
              let regex = openingLineRegex else { return false }
        let ns = trimmedLine as NSString
        return regex.firstMatch(in: trimmedLine, range: NSRange(location: 0, length: ns.length)) != nil
    }

    /// Net nesting depth change across `<details>` (+1) and `</details>` (-1) tags outside inline
    /// code spans on a single line.
    public static func depthDelta(in line: String) -> Int {
        guard line.utf8.contains(UInt8(ascii: "<")), let regex = detailsTagRegex else { return 0 }
        var delta = 0
        _ = HCMarkdownInlineHTML.outsideCode(line) { segment in
            guard segment.utf8.contains(UInt8(ascii: "<")) else { return segment }
            let ns = segment as NSString
            let matches = regex.matches(in: segment, range: NSRange(location: 0, length: ns.length))
            for match in matches {
                let token = ns.substring(with: match.range)
                delta += token.hasPrefix("</") ? -1 : 1
            }
            return segment
        }
        return delta
    }

    /// Extracts `<summary>` title and inner Markdown body from a raw `<details>` block (including
    /// partial unclosed streaming blocks), ignoring literal tags inside fenced or inline code.
    public static func extract(from rawBlock: String) -> (summary: String, body: String) {
        var working = rawBlock

        if let openRegex = openDetailsTagRegex {
            let ns = working as NSString
            if let first = openRegex.firstMatch(in: working, range: NSRange(location: 0, length: ns.length)),
               let range = Range(first.range, in: working) {
                working.removeSubrange(range)
            }
        }

        // Remove only the outermost structural closing `</details>` outside fenced and inline code.
        if let closeRegex = closeDetailsTagRegex {
            var lines = HCMarkdownRegex.normalizeLineEndings(working).components(separatedBy: "\n")
            var fence: (char: Character, count: Int)?
            var lastStructuralClose: (lineIdx: Int, range: Range<String.Index>)?
            for idx in lines.indices {
                let line = lines[idx]
                if let active = fence {
                    if HCMarkdownRegex.isClosingFence(line, char: active.char, minCount: active.count) {
                        fence = nil
                    }
                    continue
                }
                if let opened = HCMarkdownRegex.openingFence(line) {
                    fence = opened
                    continue
                }
                guard line.utf8.contains(UInt8(ascii: "<")) else { continue }
                let shielded = maskBacktickSpans(in: line)
                let ns = shielded as NSString
                if let lastMatch = closeRegex.matches(in: shielded, range: NSRange(location: 0, length: ns.length)).last,
                   let range = Range(lastMatch.range, in: line) {
                    lastStructuralClose = (idx, range)
                }
            }
            if let target = lastStructuralClose {
                lines[target.lineIdx].removeSubrange(target.range)
                working = lines.joined(separator: "\n")
            }
        }

        var summaryText = ""
        if let summaryRegex {
            let ns = working as NSString
            if let match = summaryRegex.firstMatch(in: working, range: NSRange(location: 0, length: ns.length)),
               let fullRange = Range(match.range, in: working) {
                let innerRange = match.range(at: 1)
                if innerRange.location != NSNotFound {
                    summaryText = ns.substring(with: innerRange)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                working.removeSubrange(fullRange)
            } else if let unclosedRegex = unclosedSummaryRegex,
                      let match = unclosedRegex.firstMatch(in: working, range: NSRange(location: 0, length: ns.length)),
                      let fullRange = Range(match.range, in: working) {
                let innerRange = match.range(at: 1)
                if innerRange.location != NSNotFound {
                    summaryText = ns.substring(with: innerRange)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
                working.removeSubrange(fullRange)
            }
        }

        let rewrittenSummary = HCMarkdownInlineHTML.rewrite(summaryText, inTable: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let body = working.trimmingCharacters(in: .whitespacesAndNewlines)
        return (summary: rewrittenSummary, body: body)
    }

    /// Replaces balanced backtick code spans with ASCII spaces of the exact same UTF-16 length so
    /// regex match ranges on the masked line map 1:1 back onto the original line.
    private static func maskBacktickSpans(in line: String) -> String {
        guard line.utf8.contains(UInt8(ascii: "`")) else { return line }
        let chars = Array(line)
        let n = chars.count
        var out = ""
        out.reserveCapacity(line.count)
        var i = 0
        while i < n {
            if chars[i] == "`" {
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
                if let closeEnd {
                    let utf16Len = String(chars[i ..< closeEnd]).utf16.count
                    out.append(String(repeating: " ", count: utf16Len))
                    i = closeEnd
                    continue
                }
                out.append(contentsOf: chars[i ..< runEnd])
                i = runEnd
                continue
            }
            out.append(chars[i])
            i += 1
        }
        return out
    }
}

// MARK: - Inline HTML Rewriting

/// Converts common inline HTML tags emitted by LLMs (`<br>`, `<kbd>`, `<code>`, `<b>`, `<i>`,
/// `<s>`, `<sup>`, `<sub>`, `<a href>`, `<mark>`, `<span>`, comments, etc.) into safe Markdown /
/// Unicode outside inline backtick code spans and backslash escapes.
public enum HCMarkdownInlineHTML {
    private static let commentRegex = HCMarkdownRegex.make(
        #"<!--[\s\S]*?-->"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let brFollowedByNewlineRegex = HCMarkdownRegex.make(#"<br\s*/?>[ \t]*(?=\n)"#)
    private static let brRegex = HCMarkdownRegex.make(#"<br\s*/?>"#)
    private static let codeTagRegex = HCMarkdownRegex.make(
        #"<(kbd|code|tt|samp)(?:\s[^>]*)?>(.*?)</\1\s*>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let strongTagRegex = HCMarkdownRegex.make(
        #"<(b|strong)(?:\s[^>]*)?>(.*?)</\1\s*>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let emphasisTagRegex = HCMarkdownRegex.make(
        #"<(i|em|cite|dfn|var)(?:\s[^>]*)?>(.*?)</\1\s*>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let strikeTagRegex = HCMarkdownRegex.make(
        #"<(s|del|strike)(?:\s[^>]*)?>(.*?)</\1\s*>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let supTagRegex = HCMarkdownRegex.make(
        #"<sup(?:\s[^>]*)?>(.*?)</sup\s*>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let subTagRegex = HCMarkdownRegex.make(
        #"<sub(?:\s[^>]*)?>(.*?)</sub\s*>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let anchorDoubleQuoteRegex = HCMarkdownRegex.make(
        #"<a\s[^>]*?href\s*=\s*"([^"]+)"[^>]*>(.*?)</a\s*>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let anchorSingleQuoteRegex = HCMarkdownRegex.make(
        #"<a\s[^>]*?href\s*=\s*'([^']+)'[^>]*>(.*?)</a\s*>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let pairedUnstyledTagRegex = HCMarkdownRegex.make(
        #"(?<![A-Za-z0-9_])<(a|mark|u|ins|abbr|span|small|big|font|q|time|center|div|p)(?:\s[^>]*)?>(.*?)</\1\s*>"#,
        options: [.caseInsensitive, .dotMatchesLineSeparators]
    )
    private static let standaloneUnstyledTagRegex = HCMarkdownRegex.make(
        #"(?<![A-Za-z0-9_])(?:</(?:a|mark|u|ins|abbr|span|small|big|font|q|time|center|div|p)\s*>|<(?:mark|ins|abbr|span|small|big|font|time|center|div)(?:\s[^>]*)?>|<(?:a|u|q|p)\s[^>]+>)"#
    )

    private static let superscriptTable: [Character: Character] = [
        "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴",
        "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
        "+": "⁺", "-": "⁻", "=": "⁼", "(": "⁽", ")": "⁾",
        "a": "ᵃ", "b": "ᵇ", "c": "ᶜ", "d": "ᵈ", "e": "ᵉ",
        "f": "ᶠ", "g": "ᵍ", "h": "ʰ", "i": "ⁱ", "j": "ʲ",
        "k": "ᵏ", "l": "ˡ", "m": "ᵐ", "n": "ⁿ", "o": "ᵒ",
        "p": "ᵖ", "r": "ʳ", "s": "ˢ", "t": "ᵗ", "u": "ᵘ",
        "v": "ᵛ", "w": "ʷ", "x": "ˣ", "y": "ʸ", "z": "ᶻ",
        "T": "ᵀ",
    ]

    private static let subscriptTable: [Character: Character] = [
        "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄",
        "5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉",
        "+": "₊", "-": "₋", "=": "₌", "(": "₍", ")": "₎",
        "a": "ₐ", "e": "ₑ", "h": "ₕ", "i": "ᵢ", "j": "ⱼ",
        "k": "ₖ", "l": "ₗ", "m": "ₘ", "n": "ₙ", "o": "ₒ",
        "p": "ₚ", "r": "ᵣ", "s": "ₛ", "t": "ₜ", "u": "ᵤ",
        "v": "ᵥ", "x": "ₓ",
    ]

    private static let sentinelStart: Character = "\u{10FF10}"
    private static let sentinelEnd: Character = "\u{10FF11}"

    /// Rewrites inline HTML outside balanced backtick code spans and escaped `\<` sequences.
    public static func rewrite(_ text: String, inTable: Bool = false) -> String {
        guard text.utf8.contains(UInt8(ascii: "<")) else { return text }
        return outsideCode(text, preserveEscapedAngle: true) { segment in
            rewriteSegment(segment, inTable: inTable)
        }
    }

    /// Applies `transform` only to segments outside CommonMark balanced backtick code spans.
    /// When `preserveEscapedAngle` is true, `\<` escapes are emitted verbatim so `\<br>` stays literal.
    public static func outsideCode(
        _ text: String,
        preserveEscapedAngle: Bool = false,
        _ transform: (String) -> String
    ) -> String {
        let hasTick = text.utf8.contains(UInt8(ascii: "`"))
        let hasBackslash = text.utf8.contains(UInt8(ascii: "\\"))
        guard hasTick || (preserveEscapedAngle && hasBackslash) else {
            return transform(text)
        }

        let chars = Array(text)
        let n = chars.count
        var out = ""
        out.reserveCapacity(text.count)
        var unclosedTickLengths: Set<Int> = []
        var chunkStart = 0
        var i = 0

        func flush(_ end: Int) {
            guard end > chunkStart else { return }
            out.append(transform(String(chars[chunkStart ..< end])))
        }

        while i < n {
            if chars[i] == "\\", i + 1 < n {
                let next = chars[i + 1]
                if preserveEscapedAngle, next == "<" {
                    flush(i)
                    out.append(chars[i])
                    out.append(next)
                    i += 2
                    chunkStart = i
                    continue
                }
                i += 2
                continue
            }
            if chars[i] == "`" {
                var runEnd = i
                while runEnd < n, chars[runEnd] == "`" { runEnd += 1 }
                let len = runEnd - i
                var closeEnd: Int?
                if !unclosedTickLengths.contains(len) {
                    var scan = runEnd
                    while scan < n {
                        if chars[scan] == "`" {
                            var end = scan
                            while end < n, chars[end] == "`" { end += 1 }
                            if end - scan == len {
                                closeEnd = end
                                break
                            }
                            scan = end
                        } else {
                            scan += 1
                        }
                    }
                    if closeEnd == nil {
                        unclosedTickLengths.insert(len)
                    }
                }
                if let closeEnd {
                    flush(i)
                    out.append(contentsOf: chars[i ..< closeEnd])
                    i = closeEnd
                    chunkStart = closeEnd
                    continue
                }
                i = runEnd
                continue
            }
            i += 1
        }
        flush(n)
        return out
    }

    /// Validates anchor `href` schemes: strictly permits `http`, `https`, and `mailto`.
    /// Rejects `javascript:`, `data:`, `file:`, `vbscript:`, control-character obfuscation, etc.
    public static func sanitizedAnchorURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return nil
        }
        guard let colonIndex = trimmed.firstIndex(of: ":") else { return nil }
        let scheme = String(trimmed[..<colonIndex]).lowercased()
        switch scheme {
        case "http", "https":
            guard let url = URL(string: trimmed)
                    ?? URL(string: trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""),
                  url.host?.isEmpty == false else { return nil }
            return trimmed
        case "mailto":
            let remainder = trimmed[trimmed.index(after: colonIndex)...]
            return remainder.isEmpty ? nil : trimmed
        default:
            return nil
        }
    }

    public static func unicodeSuperscript(_ text: String) -> String {
        mapUnicodeScript(text, table: superscriptTable) ?? text
    }

    public static func unicodeSubscript(_ text: String) -> String {
        mapUnicodeScript(text, table: subscriptTable) ?? text
    }

    private static func mapUnicodeScript(_ text: String, table: [Character: Character]) -> String? {
        guard !text.isEmpty else { return nil }
        var out = ""
        out.reserveCapacity(text.count)
        for ch in text {
            guard let mapped = table[ch] else { return nil }
            out.append(mapped)
        }
        return out
    }

    private static func inlineCodeLiteral(_ inner: String) -> String {
        if !inner.contains("`") {
            return "`\(inner)`"
        }
        var maxRun = 0
        var current = 0
        for ch in inner {
            if ch == "`" {
                current += 1
                if current > maxRun { maxRun = current }
            } else {
                current = 0
            }
        }
        let fence = String(repeating: "`", count: maxRun + 1)
        let needsSpace = inner.hasPrefix("`") || inner.hasSuffix("`")
        return needsSpace ? "\(fence) \(inner) \(fence)" : "\(fence)\(inner)\(fence)"
    }

    private static func rewriteSegment(_ input: String, inTable: Bool) -> String {
        guard input.utf8.contains(UInt8(ascii: "<")) else { return input }
        var s = input

        s = HCMarkdownRegex.replace(commentRegex, in: s) { _ in "" }

        var heldCodeSpans: [String] = []
        s = HCMarkdownRegex.replace(codeTagRegex, in: s) { groups in
            let codeSpan = inlineCodeLiteral(groups[2])
            let index = heldCodeSpans.count
            heldCodeSpans.append(codeSpan)
            return "\(sentinelStart)\(index)\(sentinelEnd)"
        }

        if inTable {
            s = HCMarkdownRegex.replace(brRegex, in: s) { _ in " " }
        } else {
            s = HCMarkdownRegex.replace(brFollowedByNewlineRegex, in: s) { _ in "" }
            s = HCMarkdownRegex.replace(brRegex, in: s) { _ in "\n" }
        }

        for _ in 0 ..< 2 {
            let before = s
            s = HCMarkdownRegex.replace(strongTagRegex, in: s) { groups in
                groups[2].isEmpty ? "" : "**\(groups[2])**"
            }
            s = HCMarkdownRegex.replace(emphasisTagRegex, in: s) { groups in
                groups[2].isEmpty ? "" : "*\(groups[2])*"
            }
            s = HCMarkdownRegex.replace(strikeTagRegex, in: s) { groups in
                groups[2].isEmpty ? "" : "~~\(groups[2])~~"
            }
            if s == before { break }
        }

        s = HCMarkdownRegex.replace(supTagRegex, in: s) { groups in
            unicodeSuperscript(groups[1])
        }
        s = HCMarkdownRegex.replace(subTagRegex, in: s) { groups in
            unicodeSubscript(groups[1])
        }

        let rewriteAnchor: ([String]) -> String = { groups in
            let rawURL = groups[1]
            let label = groups[2]
            guard let safeURL = sanitizedAnchorURL(rawURL) else {
                return label
            }
            let visible = label.isEmpty ? safeURL : label
            return "[\(visible)](\(safeURL))"
        }
        s = HCMarkdownRegex.replace(anchorDoubleQuoteRegex, in: s, rewriteAnchor)
        s = HCMarkdownRegex.replace(anchorSingleQuoteRegex, in: s, rewriteAnchor)
        for _ in 0 ..< 2 {
            let before = s
            s = HCMarkdownRegex.replace(pairedUnstyledTagRegex, in: s) { groups in groups[2] }
            if s == before { break }
        }
        s = HCMarkdownRegex.replace(standaloneUnstyledTagRegex, in: s) { _ in "" }

        if !heldCodeSpans.isEmpty {
            s = restoreShielded(s, held: heldCodeSpans)
        }
        return s
    }

    private static func restoreShielded(_ text: String, held: [String]) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var i = text.startIndex
        while i < text.endIndex {
            if text[i] == sentinelStart {
                let digitsStart = text.index(after: i)
                var scan = digitsStart
                while scan < text.endIndex, text[scan].isASCII, text[scan].isNumber {
                    scan = text.index(after: scan)
                }
                if scan > digitsStart, scan < text.endIndex, text[scan] == sentinelEnd,
                   let index = Int(text[digitsStart ..< scan]),
                   held.indices.contains(index) {
                    out.append(held[index])
                    i = text.index(after: scan)
                    continue
                }
            }
            out.append(text[i])
            i = text.index(after: i)
        }
        return out
    }
}
