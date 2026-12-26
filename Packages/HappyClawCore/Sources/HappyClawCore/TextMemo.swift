import Foundation
import HappyClawKit

/// Bounded, thread-safe LRU memoization for immutable text parsing results.
///
/// Chat rows re-parse their content whenever they scroll back into view, so the cache must hold
/// at least a long session's worth of messages; 24 FIFO entries made a 200+ message session
/// re-parse Markdown on almost every row that re-appeared while scrolling.
final class TextMemo<Value: Sendable>: @unchecked Sendable {
    private struct Entry {
        let value: Value
        let cost: Int
        var lastUse: UInt64
    }

    private let lock = NSLock()
    private let capacity: Int
    private let maxTotalCost: Int
    private let maxEntryCost: Int
    private var entries: [String: Entry] = [:]
    private var totalCost = 0
    private var clock: UInt64 = 0
    private var resetGeneration: UInt64 = 0

    /// - Parameters:
    ///   - capacity: maximum number of cached sources.
    ///   - maxTotalCost: bound on the summed cost of cached entries (UTF-8 size of the source
    ///     unless the caller passes a cost).
    ///   - maxEntryCost: entries costing more than this are computed but never retained.
    init(capacity: Int = 512, maxTotalCost: Int = 8_000_000, maxEntryCost: Int = 256_000) {
        self.capacity = max(1, capacity)
        self.maxTotalCost = max(1, maxTotalCost)
        self.maxEntryCost = max(0, maxEntryCost)
    }

    /// - Parameter cost: what the entry counts against the cost bounds; the UTF-8 size of
    ///   `source` when `nil`.
    func value(for source: String, cost: Int? = nil, build: () -> Value) -> Value {
        lock.lock()
        clock &+= 1
        if var entry = entries[source] {
            entry.lastUse = clock
            entries[source] = entry
            lock.unlock()
            return entry.value
        }
        let generationAtLookup = resetGeneration
        lock.unlock()

        // Build outside the lock so concurrent callers parsing other text are not serialized.
        let value = build()
        let cost = cost ?? source.utf8.count
        guard cost <= maxEntryCost else { return value }

        lock.lock(); defer { lock.unlock() }
        // 清理前开始的构建只返回给原调用者，不再写回缓存或读取清理后的同键结果。
        guard generationAtLookup == resetGeneration else { return value }
        clock &+= 1
        if let existing = entries[source] { return existing.value }
        if entries.count >= capacity || totalCost + cost > maxTotalCost {
            evictLeastRecentlyUsed(makingRoomFor: cost)
        }
        entries[source] = Entry(value: value, cost: cost, lastUse: clock)
        totalCost += cost
        return value
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        resetGeneration &+= 1
        entries.removeAll()
        totalCost = 0
    }

    var count: Int {
        lock.lock(); defer { lock.unlock() }
        return entries.count
    }

    /// The cached value for `source`, if any, without building one. Counts as a use for recency.
    func cachedValue(for source: String) -> Value? {
        lock.lock(); defer { lock.unlock() }
        guard var entry = entries[source] else { return nil }
        clock &+= 1
        entry.lastUse = clock
        entries[source] = entry
        return entry.value
    }

    /// Whether `source` is cached. Read-only: unlike `value(for:)` it neither builds nor touches recency.
    func contains(_ source: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return entries[source] != nil
    }

    /// Evicts least recently used entries until the new one fits, and at least a tenth of the
    /// capacity at once: one ordered pass per batch instead of a full scan per insert once full.
    private func evictLeastRecentlyUsed(makingRoomFor cost: Int) {
        let batch = max(1, capacity / 10)
        var removed = 0
        for (key, entry) in entries.sorted(by: { $0.value.lastUse < $1.value.lastUse }) {
            let fits = entries.count < capacity && totalCost + cost <= maxTotalCost
            if fits && removed >= batch { break }
            entries.removeValue(forKey: key)
            totalCost -= entry.cost
            removed += 1
        }
    }
}

/// Inline Markdown (`**bold**`, `` `code` ``, links) parsed once per distinct text.
public enum InlineMarkdown {
    static let cache = TextMemo<AttributedString?>(capacity: 2_048, maxTotalCost: 4_000_000, maxEntryCost: 32_000)

    static let previewCache = TextMemo<String>(capacity: 1_024, maxTotalCost: 1_000_000, maxEntryCost: 8_000)

    public static var cachedEntryCount: Int { cache.count }

    /// `nil` when Foundation cannot parse the text; callers render it as plain text.
    public static func attributed(_ raw: String, cacheResult: Bool = true) -> AttributedString? {
        guard cacheResult else { return parse(raw) }
        return cache.value(for: raw) {
            parse(raw)
        }
    }

    private static func parse(_ raw: String) -> AttributedString? {
        HCPerf.measure(.inlineMarkdownParse) { parseUnmeasured(raw) }
    }

    private static func parseUnmeasured(_ raw: String) -> AttributedString? {
        let withBreaks = replacingHTMLBreaksOutsideCode(raw)
        let (source, inserted) = cjkFlankingFixed(withBreaks)
        guard var result = try? AttributedString(
            markdown: source,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) else { return nil }
        if inserted {
            result = removingZeroWidthSpaces(from: result)
        }
        return result
    }

    private static let htmlBreakRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"<br\s*/?>"#,
        options: [.caseInsensitive]
    )

    /// Converts `<br>`, `<br/>`, `<br />` outside inline code spans into `\n` so Markdown table
    /// cells and prose using HTML line breaks wrap cleanly instead of displaying literal `<br>`.
    static func replacingHTMLBreaksOutsideCode(_ raw: String) -> String {
        guard raw.utf8.contains(UInt8(ascii: "<")),
              raw.range(of: "<br", options: .caseInsensitive) != nil,
              let regex = htmlBreakRegex else { return raw }
        let chars = Array(raw)
        let n = chars.count
        var out = ""
        out.reserveCapacity(raw.count)
        var chunkStart = 0
        var i = 0

        func flush(_ end: Int) {
            guard end > chunkStart else { return }
            let seg = String(chars[chunkStart..<end])
            let range = NSRange(seg.startIndex..., in: seg)
            out.append(regex.stringByReplacingMatches(in: seg, range: range, withTemplate: "\n"))
        }

        while i < n {
            if chars[i] == "\\", i + 1 < n {
                flush(i)
                out.append(chars[i])
                out.append(chars[i + 1])
                i += 2
                chunkStart = i
                continue
            }
            if chars[i] == "`" {
                flush(i)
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
                let stop = closeEnd ?? runEnd
                out.append(contentsOf: chars[i..<stop])
                i = stop
                chunkStart = stop
                continue
            }
            i += 1
        }
        flush(n)
        return out
    }

    /// Drops the flanking ZWSPs in one linear pass, keeping every run's attributes. Repeated
    /// `firstIndex` + `removeSubrange` was O(N²) on long CJK replies (RFC-0003 P0-6).
    static func removingZeroWidthSpaces(from source: AttributedString) -> AttributedString {
        let characters = source.characters
        var output = AttributedString()
        var segmentStart = characters.startIndex
        var index = segmentStart
        while index < characters.endIndex {
            if characters[index] == zeroWidthSpace {
                if segmentStart < index {
                    output.append(source[segmentStart..<index])
                }
                index = characters.index(after: index)
                segmentStart = index
            } else {
                index = characters.index(after: index)
            }
        }
        if segmentStart < characters.endIndex {
            output.append(source[segmentStart..<characters.endIndex])
        }
        return output
    }

    /// Plain one-line text for session-list previews: Markdown markers (`**`, `` ` ``, `#`, `- `, links)
    /// are dropped, line breaks collapse to spaces. Server previews are often cut mid-span, so any
    /// unmatched `**` left after parsing is removed too.
    public static func plainPreview(_ raw: String) -> String {
        previewCache.value(for: raw) {
            let lines = raw.split(whereSeparator: \.isNewline).map { line -> String in
                var text = line.trimmingCharacters(in: .whitespaces)
                if let marker = text.range(of: #"^(#{1,6}\s+|>\s*|[-*+]\s+|\d+[.)]\s+)"#, options: .regularExpression) {
                    text.removeSubrange(marker)
                }
                return text
            }
            let joined = lines.filter { !$0.isEmpty }.joined(separator: " ")
            let flattened = parse(joined).map { String($0.characters) } ?? joined
            return flattened
                .replacingOccurrences(of: "**", with: "")
                .replacingOccurrences(of: "__", with: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static let zeroWidthSpace: Character = "\u{200B}"

    /// CommonMark's flanking rules don't fit CJK text: in `**结论。**后面` the closing `**` is preceded by
    /// punctuation and followed by a letter, so it is not right-flanking and the bold never closes;
    /// `看**「重点」**` fails the same way on the opening side. Inserting a zero-width space between the
    /// punctuation and the delimiter run makes it flank on both sides (ZWSP is neither whitespace nor
    /// punctuation); the spaces are stripped again after parsing. Only `*` runs next to non-ASCII text are
    /// touched, so ASCII Markdown parses exactly as before, and code spans are copied verbatim.
    static func cjkFlankingFixed(_ raw: String) -> (String, Bool) {
        guard raw.contains(where: { $0 == "*" || $0 == "~" }),
              raw.unicodeScalars.contains(where: { !$0.isASCII }) else { return (raw, false) }
        let scalars = Array(raw.unicodeScalars)
        var out = String.UnicodeScalarView()
        out.reserveCapacity(scalars.count + 8)
        var inserted = false
        var i = 0

        func isPunctuation(_ s: Unicode.Scalar) -> Bool {
            switch s.properties.generalCategory {
            case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
                 .initialPunctuation, .finalPunctuation, .otherPunctuation,
                 .mathSymbol, .currencySymbol, .modifierSymbol, .otherSymbol:
                return true
            default:
                return false
            }
        }
        func isWhitespace(_ s: Unicode.Scalar?) -> Bool {
            guard let s else { return true }
            return s.properties.isWhitespace
        }
        func isLetterLike(_ s: Unicode.Scalar?) -> Bool {
            guard let s else { return false }
            return !isWhitespace(s) && !isPunctuation(s) && s != "*" && s != "~"
        }

        while i < scalars.count {
            let s = scalars[i]
            if s == "`" {
                var runEnd = i
                while runEnd < scalars.count, scalars[runEnd] == "`" { runEnd += 1 }
                let length = runEnd - i
                var close = runEnd
                var found: Int?
                while close < scalars.count {
                    if scalars[close] == "`" {
                        var end = close
                        while end < scalars.count, scalars[end] == "`" { end += 1 }
                        if end - close == length { found = end; break }
                        close = end
                    } else {
                        close += 1
                    }
                }
                let stop = found ?? runEnd
                out.append(contentsOf: scalars[i..<stop])
                i = stop
                continue
            }
            if s == "\\", i + 1 < scalars.count {
                out.append(s)
                out.append(scalars[i + 1])
                i += 2
                continue
            }
            guard s == "*" || s == "~" else {
                out.append(s)
                i += 1
                continue
            }
            var runEnd = i
            while runEnd < scalars.count, scalars[runEnd] == s { runEnd += 1 }
            let runLen = runEnd - i
            // For `~`, only fix strikethrough pairs (`~~`) so single `~` (e.g. `~100ms`) stays literal.
            if s == "~", runLen != 2 {
                out.append(contentsOf: scalars[i..<runEnd])
                i = runEnd
                continue
            }
            let prev: Unicode.Scalar? = i > 0 ? scalars[i - 1] : nil
            let next: Unicode.Scalar? = runEnd < scalars.count ? scalars[runEnd] : nil
            let touchesNonASCII = !(prev?.isASCII ?? true) || !(next?.isASCII ?? true)
            let prevPunct = prev.map(isPunctuation) ?? false
            let nextPunct = next.map(isPunctuation) ?? false
            if touchesNonASCII, prevPunct, isLetterLike(next) {
                out.append("\u{200B}")
                out.append(contentsOf: scalars[i..<runEnd])
                inserted = true
            } else if touchesNonASCII, nextPunct, isLetterLike(prev) {
                out.append(contentsOf: scalars[i..<runEnd])
                out.append("\u{200B}")
                inserted = true
            } else {
                out.append(contentsOf: scalars[i..<runEnd])
            }
            i = runEnd
        }
        return (String(out), inserted)
    }
}

/// The process-wide parsed-text caches hold message text: clear them on sign-out or account switch.
public enum ParsedTextCaches {
    public static func removeAll() {
        InlineMarkdown.cache.removeAll()
        InlineMarkdown.previewCache.removeAll()
        MarkdownReader.parsed.removeAll()
        MarkdownReader.listDepthsCache.removeAll()
        WorkspacePath.referenceCache.removeAll()
        LightweightSyntax.tokenCache.removeAll()
        HighlightedCodeCache.memo.removeAll()
        HCLaTeXMathFormatter.cache.removeAll()
        HCPlainMarkdownFormatter.displayMemo.removeAll()
        HCAnswerParts.clearCache()
    }
}
