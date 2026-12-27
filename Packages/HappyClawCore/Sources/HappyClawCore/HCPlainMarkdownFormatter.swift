import Foundation

/// Converts Markdown text into clean, single-line plain text for compact preview surfaces
/// (Inbox `AskUserQuestion` rows, WorkItem summary previews).
///
/// Design invariants:
/// - All `NSRegularExpression` instances are compiled once as `private static let` without force-try.
/// - UTF-8 byte pre-checks skip regex bridging completely on plain text with no Markdown markers.
/// - Inline code spans and backslash escapes are extracted by a strictly linear-time O(N) scanner
///   before emphasis stripping so tokens like `` `a_b_c` ``, `` `**kw` ``, and `\*literal\*` stay intact.
/// - `displayText` memoizes results via bounded `TextMemo` cleared by `ParsedTextCaches.removeAll()`.
public enum HCPlainMarkdownFormatter {
    private static let blockquoteRe = try? NSRegularExpression(pattern: #"^(?:\s*>)+\s?"#)
    private static let headingOpenRe = try? NSRegularExpression(pattern: #"^\s*#{1,6}\s+"#)
    private static let headingCloseRe = try? NSRegularExpression(pattern: #"\s+#+\s*$"#)
    private static let listMarkerRe = try? NSRegularExpression(pattern: #"^\s*(?:[-*+]|\d{1,9}[.)])\s+(?:\[[ xX]\]\s+)?"#)
    private static let literalTokenRe = try? NSRegularExpression(
        pattern: #"[A-Za-z0-9_.~-]++(?:/[A-Za-z0-9_.~-]++)+|(?<![A-Za-z0-9_.-])[A-Za-z0-9_.-]+\.[A-Za-z0-9]{1,8}"#
    )
    private static let inlineLinkRe = try? NSRegularExpression(pattern: #"!?\[([^\]\n]*)\]\([^)\n]*\)"#)
    private static let refLinkRe = try? NSRegularExpression(pattern: #"\[([^\]\n]+)\]\[[^\]\n]*\]"#)
    private static let boldStarRe = try? NSRegularExpression(pattern: #"\*\*(?=\S)([^\n]*?\S)\*\*"#)
    private static let boldUnderRe = try? NSRegularExpression(pattern: #"(^|[^A-Za-z0-9_])__(?=\S)([^\n]*?\S)__(?![A-Za-z0-9_]|\.[A-Za-z0-9])"#)
    private static let strikeRe = try? NSRegularExpression(pattern: #"(^|[^A-Za-z0-9_])~~(?=\S)([^\n]*?\S)~~(?![A-Za-z0-9_])"#)
    private static let italicStarRe = try? NSRegularExpression(pattern: #"(^|[^A-Za-z0-9_*])\*(?=\S)([^*\n]*?\S)\*(?![A-Za-z0-9_*])"#)
    private static let italicUnderRe = try? NSRegularExpression(pattern: #"(^|[^A-Za-z0-9_])_(?=\S)([^_\n]*?\S)_(?![A-Za-z0-9_])"#)
    private static let unpairedStarTickRe = try? NSRegularExpression(pattern: #"\*{2,}|`+"#)
    private static let unpairedUnderTildeRe = try? NSRegularExpression(pattern: #"_{2,}|~{2,}"#)
    private static let htmlBreakRe = try? NSRegularExpression(pattern: #"<br\s*/?>"#, options: [.caseInsensitive])
    /// Matches actual HTML tags only so Swift/TypeScript generics like `Result<String, Error>` stay intact.
    private static let htmlTagRe = try? NSRegularExpression(
        pattern: #"</?(?:a|b|blockquote|br|code|del|details|div|em|h[1-6]|hr|i|img|kbd|li|mark|ol|p|pre|s|small|span|strong|sub|summary|sup|table|tbody|td|th|thead|tr|u|ul)(?=[\s/>])[^<>]*/?>"#,
        options: [.caseInsensitive]
    )

    /// Plane-16 Supplementary PUA-B sentinels that never collide with BMP Nerd Font / Powerline glyphs (`U+E000..U+F8FF`).
    private static let sentinelStart: Character = "\u{10FF00}"
    private static let sentinelEnd: Character = "\u{10FF01}"

    /// Process-wide preview cache cleared on sign-out and account switch by `ParsedTextCaches.removeAll()`.
    static let displayMemo = TextMemo<String>(capacity: 1_024, maxTotalCost: 1_000_000, maxEntryCost: 8_000)

    /// Strips Markdown syntax into a single-line plain string. Returns `""` when the input is
    /// empty or consists solely of Markdown syntax/rules (e.g. `"---"`).
    public static func plainText(_ markdown: String) -> String {
        let normalized: String
        if markdown.utf8.contains(UInt8(ascii: "\r")) {
            normalized = markdown
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
        } else {
            normalized = markdown
        }
        var lines: [String] = []
        var activeFence: (char: Character, count: Int)?
        for rawLine in normalized.split(separator: "\n", omittingEmptySubsequences: false) {
            var line = String(rawLine)
            if let fence = activeFence {
                if isClosingFence(line, char: fence.char, minCount: fence.count) {
                    activeFence = nil
                    continue
                }
                let codeLine = collapseWhitespace(line)
                if !codeLine.isEmpty { lines.append(codeLine) }
                continue
            }
            if let opened = openingFence(line) {
                activeFence = opened
                continue
            }
            if line.utf8.contains(UInt8(ascii: ">")) {
                line = replaceTemplate(blockquoteRe, in: line, with: "")
            }
            if isRuleLine(line) || isTableDelimiterLine(line) { continue }
            line = stripHeadingAndListPrefix(line)
            if isTableRow(line) {
                line = flattenTableRow(line)
            }
            let plain = collapseWhitespace(plainLine(line))
            if !plain.isEmpty { lines.append(plain) }
        }
        return lines.joined(separator: " ")
    }

    /// Formats `raw` for display: cleans Markdown via `plainText`, falling back to the trimmed
    /// original text if stripping yields an empty string (e.g. marks-only input like `"---"`).
    public static func displayText(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return displayMemo.value(for: trimmed) {
            let cleaned = plainText(trimmed)
            return cleaned.isEmpty ? trimmed : cleaned
        }
    }

    /// Optional variant of `displayText(_:)`: returns `nil` for `nil` or whitespace-only input.
    public static func displayText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let formatted = displayText(raw)
        return formatted.isEmpty ? nil : formatted
    }

    private static func openingFence(_ line: String) -> (char: Character, count: Int)? {
        let rest = line.drop(while: \.isWhitespace)
        guard let first = rest.first, first == "`" || first == "~" else { return nil }
        let count = rest.prefix(while: { $0 == first }).count
        guard count >= 3 else { return nil }
        if first == "`", rest.dropFirst(count).contains("`") { return nil }
        return (first, count)
    }

    private static func isClosingFence(_ line: String, char: Character, minCount: Int) -> Bool {
        let rest = line.drop(while: \.isWhitespace)
        let count = rest.prefix(while: { $0 == char }).count
        return count >= minCount && rest.dropFirst(count).allSatisfy(\.isWhitespace)
    }

    private static func isRuleLine(_ line: String) -> Bool {
        var count = 0
        var marker: Character?
        for ch in line {
            if ch.isWhitespace { continue }
            guard ch == "-" || ch == "*" || ch == "_" else { return false }
            if let existing = marker, existing != ch { return false }
            marker = ch
            count += 1
        }
        return count >= 3
    }

    private static func isTableDelimiterLine(_ line: String) -> Bool {
        guard line.utf8.contains(UInt8(ascii: "-")), line.utf8.contains(UInt8(ascii: "|")) else { return false }
        var trimmed = Substring(line.trimmingCharacters(in: .whitespaces))
        if trimmed.hasPrefix("|") { trimmed = trimmed.dropFirst() }
        if trimmed.hasSuffix("|") { trimmed = trimmed.dropLast() }
        let cells = trimmed.split(separator: "|", omittingEmptySubsequences: false)
        guard !cells.isEmpty else { return false }
        for cell in cells {
            var c = Substring(cell.trimmingCharacters(in: .whitespaces))
            if c.hasPrefix(":") { c = c.dropFirst() }
            if c.hasSuffix(":") { c = c.dropLast() }
            guard !c.isEmpty, c.allSatisfy({ $0 == "-" }) else { return false }
        }
        return true
    }

    private static func stripHeadingAndListPrefix(_ line: String) -> String {
        var t = line
        // Strip list markers first so headings inside list items (e.g. `- ## Summary`) unwrap cleanly.
        if let first = t.drop(while: \.isWhitespace).first,
           first == "-" || first == "*" || first == "+" || first.isNumber {
            t = replaceTemplate(listMarkerRe, in: t, with: "")
        }
        // Only strip closing `#` sequences on genuine ATX heading lines (CommonMark §4.2).
        if t.utf8.contains(UInt8(ascii: "#")) {
            let withoutOpening = replaceTemplate(headingOpenRe, in: t, with: "")
            if withoutOpening != t {
                t = replaceTemplate(headingCloseRe, in: withoutOpening, with: "")
            }
        }
        return t
    }

    private static func isTableRow(_ line: String) -> Bool {
        line.drop(while: \.isWhitespace).first == "|"
    }

    private static func flattenTableRow(_ line: String) -> String {
        MarkdownReader.tableCells(line).filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private static func plainLine(_ line: String) -> String {
        // Fast path: plain text with no ASCII Markdown metacharacters needs zero regex bridging.
        if !hasInlineMarkdownCandidate(line) { return line }
        var held: [String] = []
        func hold(_ value: String) -> String {
            let idx = held.count
            held.append(value)
            return "\(sentinelStart)\(idx)\(sentinelEnd)"
        }
        var t = extractCodeSpansAutolinksAndEscapes(line, hold: hold)
        if t.utf8.contains(UInt8(ascii: "[")) {
            t = replaceTemplate(inlineLinkRe, in: t, with: "$1")
            t = replaceTemplate(refLinkRe, in: t, with: "$1")
        }
        // Strip paired emphasis and strikethrough BEFORE holding literal path/filename tokens so
        // wrapped tokens like `__README.md__`, `_README.md_`, and `~~old/path~~` unwrap cleanly
        // while internal/leading tokens like `__init__.py` and `~/my__dir/a~~b` stay protected.
        if t.utf8.contains(UInt8(ascii: "*")) {
            t = replaceTemplate(boldStarRe, in: t, with: "$1")
        }
        if t.utf8.contains(UInt8(ascii: "_")) {
            t = replaceTemplate(boldUnderRe, in: t, with: "$1$2")
        }
        if t.utf8.contains(UInt8(ascii: "~")) {
            t = replaceTemplate(strikeRe, in: t, with: "$1$2")
        }
        if t.utf8.contains(UInt8(ascii: "_")) {
            t = replaceTemplate(italicUnderRe, in: t, with: "$1$2")
        }
        if t.utf8.contains(UInt8(ascii: "*")) {
            t = replaceTemplate(italicStarRe, in: t, with: "$1$2")
        }
        if t.utf8.contains(UInt8(ascii: "_")) {
            t = replaceTemplate(italicUnderRe, in: t, with: "$1$2")
        }
        if t.utf8.contains(UInt8(ascii: "/")) || t.utf8.contains(UInt8(ascii: ".")) {
            t = replaceMatches(literalTokenRe, in: t) { match, ns in
                hold(ns.substring(with: match.range))
            }
        }
        if t.utf8.contains(UInt8(ascii: "*")) || t.utf8.contains(UInt8(ascii: "`")) {
            t = replaceTemplate(unpairedStarTickRe, in: t, with: "")
        }
        if t.utf8.contains(UInt8(ascii: "_")) || t.utf8.contains(UInt8(ascii: "~")) {
            t = stripUnpairedUnderTilde(t)
        }
        if t.utf8.contains(UInt8(ascii: "<")) {
            t = replaceTemplate(htmlBreakRe, in: t, with: " ")
            t = replaceTemplate(htmlTagRe, in: t, with: "")
        }
        return restoreHeld(t, held: held)
    }

    private static func hasInlineMarkdownCandidate(_ text: String) -> Bool {
        for byte in text.utf8 {
            switch byte {
            case UInt8(ascii: "`"), UInt8(ascii: "*"), UInt8(ascii: "_"), UInt8(ascii: "~"),
                 UInt8(ascii: "["), UInt8(ascii: "<"), UInt8(ascii: "\\"):
                return true
            default:
                continue
            }
        }
        return false
    }

    /// Linear-time O(N) scanner for inline code spans, `<https?://...>` autolinks (CommonMark §6.5:
    /// no backslash escaping inside autolinks), and backslash-escaped ASCII punctuation.
    /// Records unmatched backtick run lengths (cmark-gfm technique) so pathological lines never
    /// degrade to quadratic rescanning, and prevents nested sentinels across passes.
    private static func extractCodeSpansAutolinksAndEscapes(_ line: String, hold: (String) -> String) -> String {
        let hasTick = line.utf8.contains(UInt8(ascii: "`"))
        let hasEscape = line.utf8.contains(UInt8(ascii: "\\"))
        let hasAutolink = line.utf8.contains(UInt8(ascii: "<"))
        guard hasTick || hasEscape || hasAutolink else { return line }
        var out = ""
        out.reserveCapacity(line.utf8.count)
        var unmatchedTickLengths: Set<Int> = []
        var i = line.startIndex
        while i < line.endIndex {
            let ch = line[i]
            if ch == "<", let (url, afterClose) = matchAutolink(in: line, from: i) {
                out.append(hold(url))
                i = afterClose
                continue
            }
            if ch == "\\" {
                let next = line.index(after: i)
                if next < line.endIndex, isASCIIPunctuation(line[next]) {
                    out.append(hold(String(line[next])))
                    i = line.index(after: next)
                    continue
                }
                out.append(ch)
                i = next
                continue
            }
            if ch != "`" {
                out.append(ch)
                i = line.index(after: i)
                continue
            }
            var openEnd = i
            var tickCount = 0
            while openEnd < line.endIndex, line[openEnd] == "`" {
                openEnd = line.index(after: openEnd)
                tickCount += 1
            }
            if unmatchedTickLengths.contains(tickCount) {
                out.append(contentsOf: line[i..<openEnd])
                i = openEnd
                continue
            }
            var scan = openEnd
            var closeStart: String.Index?
            var closeEnd: String.Index?
            while scan < line.endIndex {
                if line[scan] == "`" {
                    var runEnd = scan
                    var runLen = 0
                    while runEnd < line.endIndex, line[runEnd] == "`" {
                        runEnd = line.index(after: runEnd)
                        runLen += 1
                    }
                    if runLen == tickCount, scan > openEnd {
                        closeStart = scan
                        closeEnd = runEnd
                        break
                    }
                    scan = runEnd
                } else {
                    scan = line.index(after: scan)
                }
            }
            if let closeStart, let closeEnd {
                let inner = String(line[openEnd..<closeStart]).trimmingCharacters(in: .whitespaces)
                out.append(hold(inner))
                i = closeEnd
            } else {
                unmatchedTickLengths.insert(tickCount)
                // Unclosed backtick run: emit literally so downstream Markdown on the line still formats.
                out.append(contentsOf: line[i..<openEnd])
                i = openEnd
            }
        }
        return out
    }

    private static func matchAutolink(in line: String, from openBracket: String.Index) -> (String, String.Index)? {
        let start = line.index(after: openBracket)
        guard start < line.endIndex else { return nil }
        let rest = line[start...]
        guard rest.hasPrefix("https://") || rest.hasPrefix("http://") else { return nil }
        var scan = start
        while scan < line.endIndex {
            let c = line[scan]
            if c == ">" {
                guard scan > start else { return nil }
                return (String(line[start..<scan]), line.index(after: scan))
            }
            if c.isWhitespace || c == "<" { return nil }
            scan = line.index(after: scan)
        }
        return nil
    }

    private static func stripUnpairedUnderTilde(_ text: String) -> String {
        replaceMatches(unpairedUnderTildeRe, in: text) { match, ns in
            let run = ns.substring(with: match.range)
            guard let range = Range(match.range, in: text),
                  range.lowerBound > text.startIndex,
                  range.upperBound < text.endIndex else {
                return ""
            }
            let before = text[text.index(before: range.lowerBound)]
            let after = text[range.upperBound]
            return isASCIIWord(before) && isASCIIWord(after) ? run : ""
        }
    }

    private static func restoreHeld(_ text: String, held: [String]) -> String {
        guard !held.isEmpty else { return text }
        var current = text
        for _ in 0..<4 {
            var out = ""
            out.reserveCapacity(current.utf8.count)
            var expanded = false
            var i = current.startIndex
            while i < current.endIndex {
                if current[i] == sentinelStart {
                    let digitsStart = current.index(after: i)
                    var scan = digitsStart
                    while scan < current.endIndex, current[scan].isASCII, current[scan].isNumber {
                        scan = current.index(after: scan)
                    }
                    if scan > digitsStart, scan < current.endIndex, current[scan] == sentinelEnd,
                       let idx = Int(current[digitsStart..<scan]), held.indices.contains(idx) {
                        out.append(held[idx])
                        expanded = true
                        i = current.index(after: scan)
                        continue
                    }
                }
                out.append(current[i])
                i = current.index(after: i)
            }
            current = out
            if !expanded { break }
        }
        return current
    }

    private static func collapseWhitespace(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func isASCIIWord(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let v = scalar.value
        return (v >= 0x30 && v <= 0x39)
            || (v >= 0x41 && v <= 0x5A)
            || (v >= 0x61 && v <= 0x7A)
            || v == 0x5F
    }

    private static func isASCIIPunctuation(_ ch: Character) -> Bool {
        guard let scalar = ch.unicodeScalars.first, ch.unicodeScalars.count == 1 else { return false }
        let v = scalar.value
        return (v >= 0x21 && v <= 0x2F)
            || (v >= 0x3A && v <= 0x40)
            || (v >= 0x5B && v <= 0x60)
            || (v >= 0x7B && v <= 0x7E)
    }

    private static func replaceTemplate(_ regex: NSRegularExpression?, in text: String, with template: String) -> String {
        guard let regex else { return text }
        let ns = text as NSString
        return regex.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: ns.length), withTemplate: template)
    }

    private static func replaceMatches(
        _ regex: NSRegularExpression?,
        in text: String,
        _ transform: (NSTextCheckingResult, NSString) -> String
    ) -> String {
        guard let regex else { return text }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        guard !matches.isEmpty else { return text }
        var out = ""
        var last = 0
        for match in matches {
            let range = match.range
            if range.location > last {
                out.append(ns.substring(with: NSRange(location: last, length: range.location - last)))
            }
            out.append(transform(match, ns))
            last = range.location + range.length
        }
        if last < ns.length {
            out.append(ns.substring(from: last))
        }
        return out
    }
}
