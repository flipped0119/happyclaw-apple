// Adapted from nwverse/persona (apple/Packages/PersonaKit/Sources/PersonaKit/AnswerParts.swift), MIT License.
// See THIRD_PARTY_NOTICES.md. Changes: parts are plain Markdown strings (HappyClaw's prose view
// spaces blocks evenly, so no per-part gap is carried), the fence and pattern helpers are local and
// crash-safe, and `HCAnswerParts.cached` memoizes the split per message.
import Foundation

/// A long finished answer cut into parts, each drawn as its own row of the chat list.
///
/// One row for a 20,000-character reply meant UIKit's self-sizing laid out the whole Markdown
/// document at once, on the main thread, every time the row was configured: a single
/// measurement took 300 ms in the simulator and froze scrolling, session switches and the end of
/// a long streamed reply. As parts, only what is near the screen is laid out.
///
/// A cut is made only between two plain top-level blocks (paragraph, ATX heading, fenced code
/// block, table), never inside a fence, a list, a quote, display math or an HTML comment, so every
/// part renders exactly as it did inside the whole answer.
public enum HCAnswerParts {
    /// Answers smaller than this many UTF-8 bytes stay one row (an O(1) check on native strings).
    public static let minimumBytes = 3_600
    /// A part ends at the first cut after it holds this many lines or bytes (about a screen).
    /// Persona's 3,000 bytes are a screen of English; a CJK character takes three bytes but about
    /// as much room as two Latin letters, so 3,000 bytes of Chinese were 1,000 characters, over a
    /// phone screen tall: a list opening at the bottom measured five or six such rows (30 ms each
    /// in the simulator) to fill one screen.
    public static let targetLines = 24
    public static let targetBytes = 1_800

    enum Kind: Equatable { case paragraph, heading, code, table }

    /// The parts of `text`, or `[]` when it stays whole (short, or no place to cut).
    public static func split(_ text: String, lines target: Int = targetLines, bytes targetSize: Int = targetBytes) -> [String] {
        guard text.utf8.count >= minimumBytes else { return [] }
        let lines = text.components(separatedBy: "\n")
        guard let (ranges, definitions) = Self.partRanges(lines, target: target, targetSize: targetSize) else { return [] }
        return ranges.map { Self.text(lines, $0) + definitions }
    }

    /// The line ranges of the parts (≥ 2) and the link definitions every part repeats; nil when
    /// the text stays whole.
    static func partRanges(_ lines: [String], target: Int, targetSize: Int) -> ([Range<Int>], String)? {
        let chunks = Self.chunks(lines)
        guard chunks.count > 1, let definitions = Self.definitions(lines, chunks) else { return nil }
        var ranges: [Range<Int>] = []
        var start = 0
        var size = (lines: 0, bytes: 0)
        for (n, chunk) in chunks.enumerated() {
            size.lines += chunk.range.count
            size.bytes += chunk.bytes
            guard n + 1 < chunks.count, size.lines >= target || size.bytes >= targetSize,
                  chunk.kind != nil, chunks[n + 1].kind != nil, chunks[n + 1].cuttable else { continue }
            ranges.append(chunks[start].range.lowerBound..<chunk.range.upperBound)
            start = n + 1
            size = (0, 0)
        }
        ranges.append(chunks[start].range.lowerBound..<lines.count)
        return ranges.count > 1 ? (ranges, definitions) : nil
    }

    /// Which part of `split(content)` holds the first case-insensitive match of `query` (a search
    /// hit), found from the match's line in `content`; 0 when the answer stays whole or there is
    /// no match. A match that runs across a cut belongs to the part it starts in.
    public static func partIndex(ofMatch query: String, in content: String) -> Int {
        guard !query.isEmpty, content.utf8.count >= minimumBytes,
              let hit = content.range(of: query, options: [.caseInsensitive]) else { return 0 }
        let lines = content.components(separatedBy: "\n")
        guard let (ranges, _) = Self.partRanges(lines, target: targetLines, targetSize: targetBytes) else { return 0 }
        let hitLine = content[..<hit.lowerBound].utf8.reduce(0) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
        return ranges.lastIndex { $0.lowerBound <= hitLine } ?? 0
    }

    // MARK: Cache

    /// `split(content)` remembered per message id. A hit compares the stored content with the
    /// given one, which is O(1) while the message keeps its string storage. Thread-safe.
    public static func cached(id: String, content: String) -> [String] {
        // Short answers never split: answer without touching the memo.
        guard content.utf8.count >= minimumBytes else { return [] }
        return PartsMemo.shared.parts(id: id, content: content)
    }

    /// Bounded by entry count and by the bytes it holds: a session of 20,000-character replies
    /// would otherwise keep 256 of them twice over (content and parts), about 10 MB.
    final class PartsMemo: @unchecked Sendable {
        static let shared = PartsMemo()
        private let lock = NSLock()
        private var memo: [String: (content: String, parts: [String], bytes: Int)] = [:]
        private var order: [String] = []
        private var totalBytes = 0
        let capacity: Int
        let byteCapacity: Int

        init(capacity: Int = 256, byteCapacity: Int = 4 << 20) {
            self.capacity = max(1, capacity)
            self.byteCapacity = max(1, byteCapacity)
        }

        /// Entries and bytes held now (tests).
        var usage: (count: Int, bytes: Int) { lock.withLock { (memo.count, totalBytes) } }

        func parts(id: String, content: String) -> [String] {
            if let hit = lock.withLock({ memo[id] }), hit.content == content { return hit.parts }
            let parts = HCAnswerParts.split(content)
            // The content and every part share no storage with each other: count both.
            let bytes = content.utf8.count + parts.reduce(0) { $0 + $1.utf8.count }
            lock.withLock {
                if let old = memo[id] {
                    totalBytes -= old.bytes
                    order.removeAll { $0 == id }
                }
                memo[id] = (content, parts, bytes)
                order.append(id)
                totalBytes += bytes
                // The newest entry always stays, even when it alone is over the byte budget.
                while order.count > 1, order.count > capacity || totalBytes > byteCapacity {
                    let evicted = order.removeFirst()
                    totalBytes -= memo.removeValue(forKey: evicted)?.bytes ?? 0
                }
            }
            return parts
        }
    }

    // MARK: Chunks

    /// A run of lines between blank lines outside code fences.
    struct Chunk {
        var range: Range<Int>
        var bytes: Int
        /// What it is when it is one plain block a cut can be next to; nil otherwise.
        var kind: Kind?
        /// Whether a cut may be made before it (not inside display math or an HTML comment).
        var cuttable: Bool
    }

    static func chunks(_ lines: [String]) -> [Chunk] {
        var out: [Chunk] = []
        var fence: Fence?
        var start: Int?
        var inMath = false, inComment = false
        var mathAtStart = false, commentAtStart = false
        func close(_ end: Int) {
            guard let s = start else { return }
            let range = s..<end
            out.append(Chunk(range: range, bytes: lines[range].reduce(0) { $0 + $1.utf8.count + 1 },
                             kind: kind(lines[range]), cuttable: !mathAtStart && !commentAtStart))
            start = nil
        }
        for (i, line) in lines.enumerated() {
            let t = line.trimmingCharacters(in: .whitespaces)
            if let f = fence {
                if f.isClosed(by: t) { fence = nil }
                continue
            }
            if t.isEmpty {
                close(i)
                continue
            }
            if start == nil {
                start = i
                mathAtStart = inMath
                commentAtStart = inComment
            }
            if let f = Fence.opening(t) {
                fence = f
                continue
            }
            if line.contains("$$"), line.components(separatedBy: "$$").count.isMultiple(of: 2) { inMath.toggle() }
            if t == "\\[" { inMath = true } else if t == "\\]" { inMath = false }
            if let open = line.range(of: "<!--", options: .backwards) {
                inComment = line.range(of: "-->", range: open.upperBound..<line.endIndex) == nil
            } else if inComment, line.contains("-->") {
                inComment = false
            }
        }
        close(lines.count)
        return out
    }

    /// What a chunk is when it is one plain block, else nil.
    static func kind(_ chunk: ArraySlice<String>) -> Kind? {
        guard let first = chunk.first, !first.hasPrefix(" "), !first.hasPrefix("\t") else { return nil }
        if let f = Fence.opening(first) {
            let body = chunk.dropFirst()
            guard let end = body.firstIndex(where: { f.isClosed(by: $0.trimmingCharacters(in: .whitespaces)) }) else {
                return .code
            }
            return end == chunk.index(before: chunk.endIndex) ? .code : nil
        }
        if atxLevel(first) != nil { return chunk.count == 1 ? .heading : nil }
        if first.hasPrefix("|") {
            let rows = Array(chunk)
            guard rows.count >= 2, isDelimiterRow(rows[1]), cells(rows[0]) == cells(rows[1]),
                  rows.dropFirst(2).allSatisfy({ $0.hasPrefix("|") }) else { return nil }
            return .table
        }
        for (n, line) in chunk.enumerated() where startsOtherBlock(line, continuation: n > 0) { return nil }
        return .paragraph
    }

    static func atxLevel(_ line: String) -> Int? {
        let hashes = line.prefix(while: { $0 == "#" }).count
        guard (1...6).contains(hashes) else { return nil }
        let rest = line.dropFirst(hashes)
        return rest.isEmpty || rest.first == " " || rest.first == "\t" ? hashes : nil
    }

    /// Whether a line of a would-be paragraph makes it something else.
    static func startsOtherBlock(_ line: String, continuation: Bool) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces)
        if t.hasPrefix(">") || t.hasPrefix("<") || t.hasPrefix("|") || line.contains("![") { return true }
        if line.contains("$") || line.contains("\\(") || line.contains("\\[") { return true }
        if Fence.opening(t) != nil || atxLevel(t) != nil || isDelimiterRow(t) { return true }
        if Pattern.listItem.matches(t) || Pattern.thematicBreak.matches(t) || Pattern.definitionStart.matches(t) { return true }
        if continuation, Pattern.setextUnderline.matches(t) { return true }
        return false
    }

    /// `NSRegularExpression` is immutable once compiled and safe to share.
    struct Pattern: @unchecked Sendable {
        let regex: NSRegularExpression?

        init(_ pattern: String) { regex = try? NSRegularExpression(pattern: pattern) }

        func matches(_ s: String) -> Bool {
            regex?.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
        }

        static let listItem = Pattern(#"^([-*+]|\d{1,9}[.)])(\s|$)"#)
        static let thematicBreak = Pattern(#"^([-*_])(\s*\1){2,}$"#)
        static let definitionStart = Pattern(#"^\[[^\]]+\]:"#)
        static let definition = Pattern(#"^\[[^\]]+\]:\s*\S+(\s+("[^"]*"|'[^']*'|\([^)]*\)))?$"#)
        static let setextUnderline = Pattern(#"^(=+|-+)$"#)
        static let delimiterRow = Pattern(#"^\|?\s*:?-+:?\s*(\|\s*:?-+:?\s*)*\|?$"#)
    }

    static func isDelimiterRow(_ line: String) -> Bool {
        line.contains("-") && Pattern.delimiterRow.matches(line.trimmingCharacters(in: .whitespaces))
            && (line.contains("|") || line.contains(":"))
    }

    static func cells(_ line: String) -> Int {
        var t = line.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\|", with: "")
        if t.hasPrefix("|") { t.removeFirst() }
        if t.hasSuffix("|") { t.removeLast() }
        return t.split(separator: "|", omittingEmptySubsequences: false).count
    }

    /// The answer's link definitions, appended to every part so references still resolve; "" when
    /// it has none, nil when one is not on a line of its own (the answer then stays whole).
    static func definitions(_ lines: [String], _ chunks: [Chunk]) -> String? {
        var found: [String] = []
        for chunk in chunks {
            for line in lines[chunk.range] {
                let t = line.trimmingCharacters(in: .whitespaces)
                guard !line.hasPrefix("    "), Pattern.definitionStart.matches(t) else { break }
                guard Pattern.definition.matches(t) else { return nil }
                found.append(t)
            }
        }
        return found.isEmpty ? "" : "\n\n" + found.joined(separator: "\n")
    }

    static func text(_ lines: [String], _ range: Range<Int>) -> String {
        var part = lines[range]
        while let last = part.last, last.trimmingCharacters(in: .whitespaces).isEmpty { part.removeLast() }
        return part.joined(separator: "\n")
    }

    /// A fenced code block's opening line (three or more backticks or tildes).
    struct Fence: Equatable {
        let marker: Character
        let length: Int

        static func opening(_ trimmed: String) -> Fence? {
            guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
            let length = trimmed.prefix(while: { $0 == first }).count
            guard length >= 3 else { return nil }
            // A backtick fence's info string may not contain backticks.
            if first == "`", trimmed.dropFirst(length).contains("`") { return nil }
            return Fence(marker: first, length: length)
        }

        func isClosed(by trimmed: String) -> Bool {
            let run = trimmed.prefix(while: { $0 == marker }).count
            return run >= length && trimmed.dropFirst(run).allSatisfy { $0 == " " || $0 == "\t" }
        }
    }
}
