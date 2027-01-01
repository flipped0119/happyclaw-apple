import Foundation

/// Incremental Markdown parsing for one reply while it streams in.
///
/// A streaming reply only grows, and growing text changes nothing but its last line. Every block
/// whose parse read only lines before that last line therefore comes out the same, so each update
/// keeps those blocks and re-parses from the first block that could still change (in practice the
/// one still being written). The result always equals `MarkdownReader.parse(content)`.
///
/// Nothing is shared: one parser belongs to one view, and the transient prefixes of a stream never
/// enter `MarkdownReader`'s global cache, where they would evict settled messages.
/// Not thread-safe; use it from one actor (the view's).
public final class MarkdownStreamingParser {
    private var source = ""
    private var lines: [String] = []
    private var spans: [MarkdownReader.BlockSpan] = []
    private var latest: [MarkdownBlock] = []

    /// Line the last update re-parsed from (0 = parsed from the top). Exposed for tests.
    public private(set) var lastResumeLine = 0
    /// Blocks the last update kept without re-parsing. Exposed for tests.
    public private(set) var lastReusedBlockCount = 0
    /// List nesting depths derived from the incremental `(lines, spans)` without re-parsing.
    public private(set) var latestListDepths: [Int: Int] = [:]

    public init() {}

    public func blocks(for content: String) -> [MarkdownBlock] {
        // Byte comparison: `==` treats canonically equivalent text as equal and would skip the parse.
        if content.utf8.elementsEqual(source.utf8) { return latest }

        if MarkdownReader.needsWholeDocumentPreprocess(content) || MarkdownReader.needsWholeDocumentPreprocess(source) {
            let parsed = MarkdownReader.parseFullSpans(content)
            spans = parsed.spans
            lines = parsed.lines
            source = content
            latest = spans.map(\.block)
            latestListDepths = MarkdownReader.listDepths(lines: parsed.lines, spans: spans)
            lastResumeLine = 0
            lastReusedBlockCount = 0
            return latest
        }

        var reusable = 0
        let newLines: [String]
        if !source.isEmpty, content.utf8.count > source.utf8.count, content.utf8.starts(with: source.utf8), !content.utf8.contains(UInt8(ascii: "\r")) {
            // Only the old last line can change; lines before it are identical.
            let oldLastLine = lines.count - 1
            while reusable < spans.count, spans[reusable].lastConsultedLine < oldLastLine { reusable += 1 }
            let appended = String(decoding: content.utf8.dropFirst(source.utf8.count), as: UTF8.self)
            newLines = Array(lines.dropLast()) + (lines[oldLastLine] + appended).components(separatedBy: "\n")
        } else {
            newLines = MarkdownReader.splitLines(content)
        }

        let kept = spans.prefix(reusable)
        let resumeLine = kept.last?.endLine ?? 0
        spans = Array(kept) + MarkdownReader.parseSpans(newLines, from: resumeLine, firstID: kept.count)
        lines = newLines
        source = content
        latest = spans.map(\.block)
        latestListDepths = MarkdownReader.listDepths(lines: newLines, spans: spans)
        lastResumeLine = resumeLine
        lastReusedBlockCount = reusable
        return latest
    }
}
