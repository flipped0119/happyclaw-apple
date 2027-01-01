// Adapted from nwverse/persona (apple/Packages/PersonaKit/Sources/PersonaKit/AnswerParts.swift), MIT License.
// See THIRD_PARTY_NOTICES.md. Changes: parts are plain Markdown strings (HappyClaw's prose view
// spaces blocks evenly, so no per-part gap is carried), link reference definitions are not copied
// into every part (`MarkdownReader` does not resolve references), the fence and pattern helpers are
// local and crash-safe, and `HCAnswerParts.cached` memoizes the split per message.
import Foundation

/// One row's worth of a long answer: Markdown, or one line chunk of a huge code block.
public struct HCAnswerPart: Equatable, Sendable {
    /// Markdown for a prose part; the chunk's code lines (no fences) for a code chunk.
    public let text: String
    public let code: HCCodeChunk?

    public init(text: String, code: HCCodeChunk? = nil) {
        self.text = text
        self.code = code
    }

    /// The part's source as it stands in the answer (a code chunk with the fences it owns).
    public var markdown: String {
        guard let code else { return text }
        var lines: [String] = []
        if code.isFirst { lines.append(code.openingFence) }
        lines.append(text)
        if code.isLast, let closing = code.closingFence { lines.append(closing) }
        return lines.joined(separator: "\n")
    }
}

/// Where a code-chunk part sits in its block.
public struct HCCodeChunk: Equatable, Sendable {
    /// The fence's info string, read as `MarkdownReader` reads it.
    public let language: String
    /// Which chunked block of the answer (0…): with the message id, the block's fold-state key.
    public let block: Int
    public let index: Int
    public let count: Int
    /// The chunk's first line within the block's code (0…).
    public let firstLine: Int
    /// Code lines in the whole block.
    public let totalLines: Int
    /// Precomputed at chunking time so collapsed/expanded HTML/SVG headers never concatenate
    /// and lowercase every chunk on SwiftUI `body` evaluation.
    public let isHTMLPreviewable: Bool
    let openingFence: String
    let closingFence: String?

    public init(language: String, block: Int, index: Int, count: Int, firstLine: Int, totalLines: Int,
                openingFence: String = "```", closingFence: String? = "```", isHTMLPreviewable: Bool = false) {
        self.language = language
        self.block = block
        self.index = index
        self.count = count
        self.firstLine = firstLine
        self.totalLines = totalLines
        self.openingFence = openingFence
        self.closingFence = closingFence
        self.isHTMLPreviewable = isHTMLPreviewable
    }

    public var isFirst: Bool { index == 0 }
    public var isLast: Bool { index == count - 1 }
}

/// A long finished answer cut into parts, each drawn as its own row of the chat list.
///
/// One row for a 20,000-character reply meant UIKit's self-sizing laid out the whole Markdown
/// document at once, on the main thread, every time the row was configured: a single
/// measurement took 300 ms in the simulator and froze scrolling, session switches and the end of
/// a long streamed reply. As parts, only what is near the screen is laid out.
///
/// A cut is made only between two plain top-level blocks (paragraph, ATX heading, fenced code
/// block, table), never inside a list, a quote, display math or an HTML comment, so every part
/// renders exactly as it did inside the whole answer. The one cut inside a block: a fenced code
/// block of more than `HCCodeChunking.minimumLines` lines is cut into line chunks
/// (`HCCodeChunk`), each its own part, drawn so that they read as one block.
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
    public static func split(_ text: String, lines target: Int = targetLines, bytes targetSize: Int = targetBytes) -> [HCAnswerPart] {
        guard text.utf8.count >= minimumBytes else { return [] }
        let effective = preprocessDocumentExtrasIfNeeded(text)
        let lines = Self.lines(effective)
        guard let layout = Self.layout(lines, target: target, targetSize: targetSize) else { return [] }
        return layout.map { $0.part(lines) }
    }

    /// Resolves document-wide footnotes and active reference-link definitions before splitting long
    /// replies into independent `HCAnswerPart` rows so references in early parts stay linked to
    /// definitions at the bottom of the reply. Leaves documents without footnotes or referenced
    /// link definitions untouched.
    private static func preprocessDocumentExtrasIfNeeded(_ text: String) -> String {
        let hasFootnoteDef = text.contains("[^") && text.contains("]:")
        let hasLinkDef = text.contains("]:")
        guard hasFootnoteDef || hasLinkDef else { return text }

        var working = text
        if hasFootnoteDef {
            let extracted = HCMarkdownFootnotes.extract(working)
            if !extracted.footnotes.isEmpty {
                let footer = extracted.footnotes.map { "\($0.number). \($0.body)" }.joined(separator: "\n")
                working = extracted.text + "\n\n---\n\n" + footer
            } else {
                working = extracted.text
            }
        }
        if hasLinkDef, HCMarkdownLinkDefinitions.hasActiveReferenceUsage(in: working) {
            working = HCMarkdownLinkDefinitions.resolve(working)
        }
        return working
    }

    /// The lines of `text`, with Windows line ends (`\r\n`) read as `\n`. Every check here trims
    /// spaces and tabs only, so a kept `\r` made "```\r" fail to close its fence and the rest of
    /// the answer became code; parts never carry a stray `\r` either. Line indices are unchanged.
    static func lines(_ text: String) -> [String] {
        let normalized = text.utf8.contains(UInt8(ascii: "\r")) ? text.replacingOccurrences(of: "\r\n", with: "\n") : text
        return normalized.components(separatedBy: "\n")
    }

    /// One part before its text is copied out: prose lines, or one chunk of a long code block.
    struct PartLayout: Equatable {
        /// Source lines the part covers (a code chunk's first and last parts include the fences).
        var lines: Range<Int>
        var code: HCCodeChunk?

        func part(_ all: [String]) -> HCAnswerPart {
            guard let code else { return HCAnswerPart(text: HCAnswerParts.text(all, lines), code: nil) }
            let dropsClosing = code.isLast && code.closingFence != nil
            let body = lines.lowerBound + (code.isFirst ? 1 : 0)..<lines.upperBound - (dropsClosing ? 1 : 0)
            return HCAnswerPart(text: all[body].joined(separator: "\n"), code: code)
        }
    }

    /// The parts (≥ 2) with their source lines; nil when the text stays whole. Link reference
    /// definitions stay where the answer has them: `MarkdownReader` never resolves `[x][1]`, so
    /// copying them into every part only added a stray paragraph to each.
    static func layout(_ lines: [String], target: Int, targetSize: Int) -> [PartLayout]? {
        let chunks = Self.chunks(lines)
        guard !chunks.isEmpty else { return nil }
        var parts: [PartLayout] = []
        var start = 0
        var size = (lines: 0, bytes: 0)
        var codeBlocks = 0
        for (n, chunk) in chunks.enumerated() {
            if let code = longCode(lines, chunks, at: n) {
                // A huge fence is parts of its own: cut before it (its column-0 fence starts a new
                // block whatever came before) and after it.
                if start < n { parts.append(PartLayout(lines: chunks[start].range.lowerBound..<chunks[n - 1].range.upperBound)) }
                parts.append(contentsOf: codeParts(lines, chunk.range, closed: code.closed, block: codeBlocks))
                codeBlocks += 1
                start = n + 1
                size = (0, 0)
                continue
            }
            size.lines += chunk.range.count
            size.bytes += chunk.bytes
            guard n + 1 < chunks.count, size.lines >= target || size.bytes >= targetSize,
                  chunk.kind != nil, chunks[n + 1].kind != nil, chunks[n + 1].cuttable else { continue }
            parts.append(PartLayout(lines: chunks[start].range.lowerBound..<chunk.range.upperBound))
            start = n + 1
            size = (0, 0)
        }
        if start < chunks.count { parts.append(PartLayout(lines: chunks[start].range.lowerBound..<lines.count)) }
        return parts.count > 1 ? parts : nil
    }

    /// Whether chunk `n` is a fenced block long enough to be cut into line chunks, and whether its
    /// fence is closed. Only where a cut is safe on both sides (not inside math or a comment).
    static func longCode(_ lines: [String], _ chunks: [Chunk], at n: Int) -> (body: Int, closed: Bool)? {
        let chunk = chunks[n]
        guard chunk.kind == .code, chunk.cuttable, n + 1 == chunks.count || chunks[n + 1].cuttable,
              let first = chunk.range.first, let fence = Fence.opening(lines[first]),
              // A Mermaid fence is drawn as one diagram, not as code: it stays whole.
              fenceLanguage(lines[first]).split(whereSeparator: { $0.isWhitespace }).first?.lowercased() != "mermaid" else { return nil }
        let last = chunk.range.upperBound - 1
        let closed = last > first && fence.isClosed(by: lines[last].trimmingCharacters(in: .whitespaces))
        let body = chunk.range.count - 1 - (closed ? 1 : 0)
        return body > HCCodeChunking.minimumLines ? (body, closed) : nil
    }

    /// The info string of an opening fence line, read as `MarkdownReader` reads it, so a chunk's
    /// label and highlighting match the whole block's.
    static func fenceLanguage(_ opening: String) -> String {
        let trimmed = opening.trimmingCharacters(in: .whitespacesAndNewlines)
        let marker = trimmed.prefix(while: { $0 == trimmed.first })
        return String(trimmed.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
    }

    /// The line-chunk parts of the fenced block on `range`.
    static func codeParts(_ lines: [String], _ range: Range<Int>, closed: Bool, block: Int) -> [PartLayout] {
        let opening = lines[range.lowerBound]
        let language = fenceLanguage(opening)
        let bodyStart = range.lowerBound + 1
        let bodyCount = range.count - 1 - (closed ? 1 : 0)
        let bodyEnd = bodyStart + max(0, bodyCount)
        let htmlPreviewable = isHTMLPreviewableCodeLines(language: language, lines: lines[bodyStart..<bodyEnd])
        let chunkRanges = HCCodeChunking.ranges(lineCount: bodyCount)
        return chunkRanges.enumerated().map { index, chunk in
            let isFirst = index == 0, isLast = index == chunkRanges.count - 1
            let lower = bodyStart + chunk.lowerBound - (isFirst ? 1 : 0)
            let upper = bodyStart + chunk.upperBound + (isLast && closed ? 1 : 0)
            return PartLayout(lines: lower..<upper, code: HCCodeChunk(
                language: language, block: block, index: index, count: chunkRanges.count,
                firstLine: chunk.lowerBound, totalLines: bodyCount,
                openingFence: opening, closingFence: closed ? lines[range.upperBound - 1] : nil,
                isHTMLPreviewable: htmlPreviewable
            ))
        }
    }

    /// Scans code lines once at chunking time (zero full-block concatenation) to determine whether
    /// an HTML/SVG block contains a complete previewable root tag (`<html`, `<!doctype`, `<svg`, `<body`).
    static func isHTMLPreviewableCodeLines(language: String, lines: ArraySlice<String>) -> Bool {
        let canonical = language
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isWhitespace)
            .first?
            .lowercased() ?? ""
        guard canonical == "html" || canonical == "svg" else { return false }
        for line in lines {
            guard line.utf8.contains(UInt8(ascii: "<")) else { continue }
            if line.range(of: "<html", options: .caseInsensitive) != nil
                || line.range(of: "<!doctype", options: .caseInsensitive) != nil
                || line.range(of: "<svg", options: .caseInsensitive) != nil
                || line.range(of: "<body", options: .caseInsensitive) != nil {
                return true
            }
        }
        return false
    }

    /// Which part of `split(content)` holds the first case-insensitive match of `query` (a search
    /// hit), found from the match's line in `content`; 0 when the answer stays whole or there is
    /// no match. A match that runs across a cut belongs to the part it starts in; a match on a
    /// huge code block's line belongs to the line chunk that holds that line.
    public static func partIndex(ofMatch query: String, in content: String) -> Int {
        guard !query.isEmpty, content.utf8.count >= minimumBytes else { return 0 }
        let effective = preprocessDocumentExtrasIfNeeded(content)
        guard let hit = effective.range(of: query, options: [.caseInsensitive]) else { return 0 }
        let lines = Self.lines(effective)
        guard let layout = Self.layout(lines, target: targetLines, targetSize: targetBytes) else { return 0 }
        let hitLine = effective[..<hit.lowerBound].utf8.reduce(0) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
        return layout.lastIndex { $0.lines.lowerBound <= hitLine } ?? 0
    }

    /// The whole code of chunked block `block`, joined from its chunks (copy and share copy the
    /// block, not the chunk a row shows); nil when `parts` holds no such block.
    public static func code(ofBlock block: Int, in parts: [HCAnswerPart]) -> String? {
        let chunks = parts.compactMap { part in part.code?.block == block ? part.text : nil }
        return chunks.isEmpty ? nil : chunks.joined(separator: "\n")
    }

    /// Indices of the parts a reader sees: a collapsed huge code block shows only its first chunk
    /// (cut to `HCCodeFold.collapsedLines` by the view). `isExpanded` is asked once per block.
    public static func visiblePartIndices(_ parts: [HCAnswerPart], isExpanded: (Int) -> Bool) -> [Int] {
        var expanded: [Int: Bool] = [:]
        return parts.indices.filter { index in
            guard let code = parts[index].code, code.index > 0 else { return true }
            if let known = expanded[code.block] { return known }
            let value = isExpanded(code.block)
            expanded[code.block] = value
            return value
        }
    }

    // MARK: Cache

    /// `split(content)` remembered per message id. A hit compares the stored content with the
    /// given one, which is O(1) while the message keeps its string storage. Thread-safe.
    public static func cached(id: String, content: String) -> [HCAnswerPart] {
        // Short answers never split: answer without touching the memo.
        guard content.utf8.count >= minimumBytes else { return [] }
        return PartsMemo.shared.parts(id: id, content: content)
    }

    /// Clears the process-wide split cache (called on sign-out / account switch).
    public static func clearCache() {
        PartsMemo.shared.removeAll()
    }

    /// Bounded by entry count and by the bytes it holds: a session of 20,000-character replies
    /// would otherwise keep 256 of them twice over (content and parts), about 10 MB.
    final class PartsMemo: @unchecked Sendable {
        static let shared = PartsMemo()
        private let lock = NSLock()
        private var memo: [String: (content: String, parts: [HCAnswerPart], bytes: Int)] = [:]
        private var order: [String] = []
        private var totalBytes = 0
        let capacity: Int
        let byteCapacity: Int

        init(capacity: Int = 256, byteCapacity: Int = 4 << 20) {
            self.capacity = max(1, capacity)
            self.byteCapacity = max(1, byteCapacity)
        }

        func removeAll() {
            lock.withLock {
                memo.removeAll()
                order.removeAll()
                totalBytes = 0
            }
        }

        /// Entries and bytes held now (tests).
        var usage: (count: Int, bytes: Int) { lock.withLock { (memo.count, totalBytes) } }

        func parts(id: String, content: String) -> [HCAnswerPart] {
            if let hit = lock.withLock({ memo[id] }), hit.content == content { return hit.parts }
            let parts = HCAnswerParts.split(content)
            // The content and every part share no storage with each other: count both.
            let bytes = content.utf8.count + parts.reduce(0) { $0 + $1.text.utf8.count }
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

    private static let detailsOpenTagRegex = try? NSRegularExpression(pattern: #"<details(?:\s[^>]*)?>"#, options: [.caseInsensitive])
    private static let detailsCloseTagRegex = try? NSRegularExpression(pattern: #"</details\s*>"#, options: [.caseInsensitive])

    static func chunks(_ lines: [String]) -> [Chunk] {
        var out: [Chunk] = []
        var fence: Fence?
        var start: Int?
        var inMath = false, inComment = false, detailsDepth = 0
        var mathAtStart = false, commentAtStart = false, detailsAtStart = false
        func close(_ end: Int) {
            guard let s = start else { return }
            let range = s..<end
            out.append(Chunk(range: range, bytes: lines[range].reduce(0) { $0 + $1.utf8.count + 1 },
                             kind: kind(lines[range]), cuttable: !mathAtStart && !commentAtStart && !detailsAtStart))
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
                detailsAtStart = detailsDepth > 0
            }
            if let f = Fence.opening(t) {
                fence = f
                continue
            }
            let withoutInlineCode = stripInlineCodeSpans(line)
            if withoutInlineCode.contains("$$"), withoutInlineCode.components(separatedBy: "$$").count.isMultiple(of: 2) { inMath.toggle() }
            if t == "\\[" { inMath = true } else if t == "\\]" { inMath = false }
            if let open = line.range(of: "<!--", options: .backwards) {
                inComment = line.range(of: "-->", range: open.upperBound..<line.endIndex) == nil
            } else if inComment, line.contains("-->") {
                inComment = false
            }
            if !inComment, withoutInlineCode.utf8.contains(UInt8(ascii: "<")) {
                let nsRange = NSRange(location: 0, length: (withoutInlineCode as NSString).length)
                let opens = detailsOpenTagRegex?.numberOfMatches(in: withoutInlineCode, range: nsRange) ?? 0
                let closes = detailsCloseTagRegex?.numberOfMatches(in: withoutInlineCode, range: nsRange) ?? 0
                if opens > 0 || closes > 0 {
                    detailsDepth = max(0, detailsDepth + opens - closes)
                }
            }
        }
        close(lines.count)
        return out
    }

    private static func stripInlineCodeSpans(_ line: String) -> String {
        guard line.contains("`") else { return line }
        let chars = Array(line)
        let n = chars.count
        var out = ""
        out.reserveCapacity(n)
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
                    i = closeEnd
                    continue
                }
                out.append(contentsOf: chars[i..<runEnd])
                i = runEnd
                continue
            }
            out.append(chars[i])
            i += 1
        }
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

    static func text(_ lines: [String], _ range: Range<Int>) -> String {
        var part = lines[range]
        while let last = part.last, last.trimmingCharacters(in: .whitespaces).isEmpty { part.removeLast() }
        return part.joined(separator: "\n")
    }

    /// A fenced code block's opening line (three or more backticks or tildes).
    struct Fence: Equatable, Sendable {
        let marker: Character
        let length: Int

        nonisolated static func opening<S: StringProtocol>(_ trimmed: S) -> Fence? {
            guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
            let length = trimmed.prefix(while: { $0 == first }).count
            guard length >= 3 else { return nil }
            // A backtick fence's info string may not contain backticks.
            if first == "`", trimmed.dropFirst(length).contains("`") { return nil }
            return Fence(marker: first, length: length)
        }

        nonisolated func isClosed<S: StringProtocol>(by trimmed: S) -> Bool {
            let run = trimmed.prefix(while: { $0 == marker }).count
            return run >= length && trimmed.dropFirst(run).allSatisfy { $0 == " " || $0 == "\t" }
        }
    }
}
