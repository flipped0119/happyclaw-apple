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
/// first `collapsedLines`, a fade and "展开全部 N 行". Streaming blocks always show everything.
public enum HCCodeFold {
    public static let minimumLines = 60
    public static let collapsedLines = 30

    public static func isFoldable(lineCount: Int, isStreaming: Bool) -> Bool {
        !isStreaming && lineCount > minimumLines
    }

    /// Lines a block of `lineCount` lines shows.
    public static func shownLineCount(_ lineCount: Int, isExpanded: Bool, isStreaming: Bool) -> Int {
        isFoldable(lineCount: lineCount, isStreaming: isStreaming) && !isExpanded ? collapsedLines : max(0, lineCount)
    }

    /// The first `count` lines of `code`, without copying the rest.
    public static func prefix(_ code: String, lines count: Int) -> Substring {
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
    /// `ChatRowUIStateStore` part key of Markdown block `id` of a message drawn as one row.
    public static func stateKey(markdownBlock id: Int) -> String { "code:b\(id)" }
}

/// The chunks of a code block that is still streaming: whole `linesPerChunk`-line chunks are
/// sealed and kept (same strings, so their views skip re-layout); only the open tail changes.
///
/// A growing block re-uses every sealed chunk and scans only the lines after them, so each
/// revealed word costs the open chunk, not the block. Not thread-safe; one per view.
public final class HCStreamingCodeChunks {
    public private(set) var sealed: [String] = []
    public private(set) var tail = ""
    /// Bytes of the code covered by `sealed` (each chunk plus its line break).
    private var sealedBytes = 0
    private var source = ""

    public init() {}

    /// Chunks of `code`. A `code` that does not extend the last one starts over.
    @discardableResult
    public func update(_ code: String) -> (sealed: [String], tail: String) {
        if code.utf8.elementsEqual(source.utf8) { return (sealed, tail) }
        if !(code.utf8.count >= sealedBytes && code.utf8.starts(with: source.utf8.prefix(sealedBytes))) {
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
        return (sealed, tail)
    }
}
