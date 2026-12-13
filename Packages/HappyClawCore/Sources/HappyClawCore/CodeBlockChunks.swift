import Foundation

/// How a huge fenced code block is cut into line chunks, each laid out on its own.
///
/// One 300-line block was one `Text`: self-sizing laid out (and Core Animation drew) every line
/// at once whenever its row came near the screen, and a streaming block redrew all of it on every
/// revealed word. In chunks of `linesPerChunk`, only the chunks near the screen (or, while
/// streaming, only the open last chunk) are laid out and drawn.
///
/// Settled and streaming blocks use the same 40-line grid from the first code line, so a chunk
/// highlighted while it streamed is found in `HighlightedCodeCache` once the reply settles.
public enum HCCodeChunking {
    /// A block is chunked when it has more code lines than this.
    public static let minimumLines = 60
    public static let linesPerChunk = 40
    /// A settled block's last chunk shorter than this joins the chunk before it.
    static let shortestLastChunk = 10

    /// Line ranges of a settled block of `lineCount` code lines: one range when it is not chunked.
    public static func ranges(lineCount: Int) -> [Range<Int>] {
        guard lineCount > minimumLines else { return [0..<max(0, lineCount)] }
        var ranges: [Range<Int>] = []
        var start = 0
        while start < lineCount {
            let end = min(start + linesPerChunk, lineCount)
            ranges.append(start..<end)
            start = end
        }
        if ranges.count > 1, let last = ranges.last, last.count < shortestLastChunk {
            ranges.removeLast()
            let previous = ranges.removeLast()
            ranges.append(previous.lowerBound..<last.upperBound)
        }
        return ranges
    }

    /// The lines of `code` (split on `\n` only, as `MarkdownReader` joins them).
    public static func lines(_ code: String) -> [Substring] {
        code.split(separator: "\n", omittingEmptySubsequences: false)
    }
}

/// The collapsed state of long code blocks: over `minimumLines` lines a settled block shows its
/// first `collapsedLines`, a fade and "展开全部 N 行". Streaming blocks and exports (share
/// images, export text views) always show everything.
public enum HCCodeFold {
    public static let minimumLines = 60
    public static let collapsedLines = 30

    public static func isFoldable(lineCount: Int, isStreaming: Bool, exportMode: Bool = false) -> Bool {
        !isStreaming && !exportMode && lineCount > minimumLines
    }

    /// Lines a block of `lineCount` lines shows.
    public static func shownLineCount(_ lineCount: Int, isExpanded: Bool, isStreaming: Bool, exportMode: Bool = false) -> Int {
        isFoldable(lineCount: lineCount, isStreaming: isStreaming, exportMode: exportMode) && !isExpanded
            ? collapsedLines : max(0, lineCount)
    }

    /// The first `count` lines of `code`, without copying the rest.
    public static func prefix<S: StringProtocol>(_ code: S, lines count: Int) -> S.SubSequence {
        var seen = 0
        var index = code.startIndex
        while index < code.endIndex {
            if code[index] == "\n" {
                seen += 1
                if seen == count { return code[..<index] }
            }
            index = code.index(after: index)
        }
        return code[...]
    }

    /// `ChatRowUIStateStore` part key of chunked block `block` of a split answer.
    public static func stateKey(chunkedBlock block: Int) -> String { "code:c\(block)" }
    /// `ChatRowUIStateStore` part key of Markdown block `id` of a message drawn as one row, or of
    /// part `part` of a split answer: each part is parsed on its own and numbers its blocks from
    /// 0, so without the part two blocks of one answer would share a key.
    public static func stateKey(markdownBlock id: Int, part: Int? = nil) -> String {
        part.map { "code:p\($0)b\(id)" } ?? "code:b\(id)"
    }

    /// Identifies a long block by its first `HCCodeChunking.linesPerChunk` lines (`\r` ignored):
    /// the sealed first chunk of a streaming block, the first chunk row of a split answer and the
    /// whole block of a one-row answer all give the same value, so a block the reader watched
    /// stream can be found again once its reply settles under its final message id.
    public static func fingerprint(_ code: some StringProtocol) -> Int {
        var hasher = Hasher()
        var lines = 0
        for byte in code.utf8 where byte != UInt8(ascii: "\r") {
            if byte == UInt8(ascii: "\n") {
                lines += 1
                if lines == HCCodeChunking.linesPerChunk { break }
            }
            hasher.combine(byte)
        }
        return hasher.finalize()
    }

    /// Id of the Markdown block (`MarkdownReader.parse(content)`) the first case-insensitive match
    /// of `query` starts in, when that block is a fenced code block; nil otherwise.
    public static func markdownCodeBlock(holdingMatch query: String, in content: String) -> Int? {
        guard !query.isEmpty, let hit = content.range(of: query, options: [.caseInsensitive]) else { return nil }
        let hitLine = content[..<hit.lowerBound].utf8.reduce(0) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 }
        let lines = content.components(separatedBy: "\n")
        guard let span = MarkdownReader.parseSpans(lines, from: 0, firstID: 0).first(where: { $0.endLine > hitLine }),
              case let .codeBlock(id, _, _) = span.block else { return nil }
        return id
    }
}

/// The chunks of a code block that is still streaming: whole `linesPerChunk`-line chunks are
/// sealed and kept (same strings, so their views skip re-layout); only the open tail changes.
///
/// A growing block re-uses every sealed chunk and scans only the lines after them, so each
/// revealed word costs the open chunk, not the block. Not thread-safe; one per view.
public final class HCStreamingCodeChunks {
    public private(set) var sealed: [String] = []
    public private(set) var tail = ""
    /// Code lines seen so far (sealed chunks and the open tail).
    public private(set) var lineCount = 0
    /// Bytes of the code covered by `sealed` (each chunk plus its line break).
    private var sealedBytes = 0
    private var source = ""
    /// Set by the owner once it noted this block as long (`ChatRowUIStateStore`); not reset.
    public var notedLong = false

    /// How many bytes before the end of the last code are checked when a longer one arrives.
    static let continuationProbe = 64

    public init() {}

    /// Chunks of `code`. A `code` that does not extend the last one starts over.
    ///
    /// Each revealed word costs the new bytes, not the block: equal lengths are compared whole
    /// (an unchanged code shares its storage, so that is O(1)), a longer code is taken as the
    /// last one plus what follows when its bytes at the end of the last code are unchanged. A
    /// streamed reply only ever grows; anything else (shorter, or a different end) starts over.
    @discardableResult
    public func update(_ code: String) -> (sealed: [String], tail: String) {
        let count = code.utf8.count, sourceCount = source.utf8.count
        if count == sourceCount, code == source { return (sealed, tail) }
        if !(count > sourceCount && Self.continues(source, with: code)) {
            sealed = []
            sealedBytes = 0
        }
        source = code
        let rest = code.utf8.dropFirst(sealedBytes)
        var lines = String(decoding: rest, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        // A chunk is sealed once the line after its last one has started: its last line is final.
        while lines.count > HCCodeChunking.linesPerChunk {
            let chunk = lines.prefix(HCCodeChunking.linesPerChunk).joined(separator: "\n")
            sealed.append(chunk)
            sealedBytes += chunk.utf8.count + 1
            lines.removeFirst(HCCodeChunking.linesPerChunk)
        }
        tail = lines.joined(separator: "\n")
        lineCount = sealed.count * HCCodeChunking.linesPerChunk + lines.count
        return (sealed, tail)
    }

    /// Whether `code` (longer) holds `source`'s last `continuationProbe` bytes where `source` has them.
    static func continues(_ source: String, with code: String) -> Bool {
        let probe = min(continuationProbe, source.utf8.count)
        let start = source.utf8.count - probe
        return code.utf8.dropFirst(start).prefix(probe).elementsEqual(source.utf8.suffix(probe))
    }
}
