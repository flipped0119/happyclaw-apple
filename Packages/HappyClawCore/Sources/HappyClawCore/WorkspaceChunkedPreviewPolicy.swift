import Foundation

/// Off-main line chunking for large source, log, JSON, and plain-text file previews (PM-493).
///
/// Splits text into fixed-size line blocks (default 8 lines per block) while preserving empty lines,
/// CRLF/LF normalization, and trailing newlines so `LazyVStack` lays out only visible blocks.
public enum WorkspaceTextChunking {
    public static let defaultLinesPerChunk = 8
    /// Files at or above this byte size are chunked off the main thread in `OffMainWork.run`.
    public static let asyncChunkingByteThreshold = 8_192

    public struct TextChunk: Identifiable, Equatable, Sendable {
        public let id: Int
        /// 1-based inclusive line number of the first line in this chunk.
        public let startLine: Int
        /// 1-based inclusive line number of the last line in this chunk.
        public let endLine: Int
        public let lines: [String]
        /// Exact chunk lines joined with `"\n"`.
        public let joinedText: String
        /// Display text with empty lines padded to `" "` so multi-line `Text` never collapses
        /// blank line height relative to the line-number gutter. Shared by both off-main cache
        /// pre-warming and view rendering so cache keys always match.
        public let displayText: String
        /// 1-based line numbers joined with `"\n"` for the gutter column.
        public let gutterText: String
        /// `true` when any line contains non-ASCII UTF-8 bytes (e.g. CJK or emoji) whose line box
        /// height can exceed ASCII-only gutter digits; views use per-line rows for those chunks so
        /// line numbers never drift vertically.
        public let hasNonASCII: Bool

        public var lineCount: Int { lines.count }

        public init(id: Int, startLine: Int, lines: [String]) {
            self.id = id
            self.startLine = startLine
            self.endLine = startLine + max(0, lines.count - 1)
            self.lines = lines
            self.joinedText = lines.joined(separator: "\n")
            self.displayText = lines.map { $0.isEmpty ? " " : $0 }.joined(separator: "\n")
            self.hasNonASCII = lines.contains { line in line.utf8.contains { $0 >= 0x80 } }
            if lines.isEmpty {
                self.gutterText = ""
            } else {
                var numbers: [String] = []
                numbers.reserveCapacity(lines.count)
                for lineNumber in startLine...(startLine + lines.count - 1) {
                    numbers.append(String(lineNumber))
                }
                self.gutterText = numbers.joined(separator: "\n")
            }
        }
    }

    public struct Document: Equatable, Sendable {
        public let chunks: [TextChunk]
        public let totalLines: Int
        public let gutterDigits: Int

        public init(chunks: [TextChunk], totalLines: Int) {
            self.chunks = chunks
            self.totalLines = totalLines
            self.gutterDigits = max(2, String(max(1, totalLines)).count)
        }
    }

    /// Splits `content` into lines while normalizing CRLF (`\r\n`) and standalone CR (`\r`) to LF
    /// boundaries and preserving every empty line as well as any trailing newline.
    ///
    /// Invariant for LF input: `splitLines(s).joined(separator: "\n") == s`.
    public static func splitLines(_ content: String) -> [String] {
        guard !content.isEmpty else { return [""] }
        var lines: [String] = []
        let utf8 = content.utf8
        lines.reserveCapacity(utf8.count / 40 + 1)

        var lineStart = utf8.startIndex
        var index = utf8.startIndex
        while index < utf8.endIndex {
            let byte = utf8[index]
            if byte == 0x0A { // \n
                lines.append(String(decoding: utf8[lineStart..<index], as: UTF8.self))
                index = utf8.index(after: index)
                lineStart = index
            } else if byte == 0x0D { // \r or \r\n
                lines.append(String(decoding: utf8[lineStart..<index], as: UTF8.self))
                let next = utf8.index(after: index)
                if next < utf8.endIndex, utf8[next] == 0x0A {
                    index = utf8.index(after: next)
                } else {
                    index = next
                }
                lineStart = index
            } else {
                index = utf8.index(after: index)
            }
        }
        // Always append the final slice (even when empty after a trailing newline) so trailing
        // newlines and empty lines remain lossless.
        lines.append(String(decoding: utf8[lineStart..<utf8.endIndex], as: UTF8.self))
        return lines
    }

    /// Chunks `content` into blocks of at most `linesPerChunk` lines (clamped to >= 1).
    public static func chunk(
        _ content: String,
        linesPerChunk: Int = defaultLinesPerChunk
    ) -> Document {
        let size = max(1, linesPerChunk)
        let lines = splitLines(content)
        var chunks: [TextChunk] = []
        chunks.reserveCapacity((lines.count + size - 1) / size)
        var offset = 0
        var chunkID = 0
        while offset < lines.count {
            let end = min(offset + size, lines.count)
            let slice = Array(lines[offset..<end])
            chunks.append(TextChunk(id: chunkID, startLine: offset + 1, lines: slice))
            offset = end
            chunkID += 1
        }
        return Document(chunks: chunks, totalLines: lines.count)
    }
}

/// Groups unified diff lines into same-kind chunks (up to 8 lines each) so long git diffs render
/// lazily with one uniform tint per chunk instead of per-line text views (Alma `714e666c`/`d70ba0c6`).
public enum WorkspaceDiffChunking {
    public static let defaultLinesPerChunk = 8

    public struct DiffChunk: Identifiable, Equatable, Sendable {
        public let id: Int
        public let kind: UnifiedDiffLine.Kind
        public let lines: [UnifiedDiffLine]
        public let oldLineNumbersText: String
        public let newLineNumbersText: String
        public let bodyText: String
        /// `true` when any diff line contains non-ASCII characters (CJK/emoji) whose taller line
        /// metrics require per-line rows to keep line numbers aligned 1:1.
        public let hasNonASCII: Bool

        public init(id: Int, kind: UnifiedDiffLine.Kind, lines: [UnifiedDiffLine]) {
            self.id = id
            self.kind = kind
            self.lines = lines
            self.oldLineNumbersText = lines.map { $0.oldLine.map(String.init) ?? "" }.joined(separator: "\n")
            self.newLineNumbersText = lines.map { $0.newLine.map(String.init) ?? "" }.joined(separator: "\n")
            self.bodyText = lines.map { $0.text.isEmpty ? " " : $0.text }.joined(separator: "\n")
            self.hasNonASCII = lines.contains { line in line.text.utf8.contains { $0 >= 0x80 } }
        }
    }

    public static func chunk(
        _ lines: [UnifiedDiffLine],
        linesPerChunk: Int = defaultLinesPerChunk
    ) -> [DiffChunk] {
        guard !lines.isEmpty else { return [] }
        let limit = max(1, linesPerChunk)
        var chunks: [DiffChunk] = []
        chunks.reserveCapacity((lines.count + limit - 1) / limit)
        var index = 0
        var chunkID = 0
        while index < lines.count {
            let kind = lines[index].kind
            var end = index + 1
            while end < lines.count, end - index < limit, lines[end].kind == kind {
                end += 1
            }
            chunks.append(DiffChunk(id: chunkID, kind: kind, lines: Array(lines[index..<end])))
            index = end
            chunkID += 1
        }
        return chunks
    }

    public static func parseAndChunk(
        _ diff: String,
        linesPerChunk: Int = defaultLinesPerChunk
    ) -> [DiffChunk] {
        let normalized = WorkspaceTextChunking.splitLines(diff).joined(separator: "\n")
        return chunk(UnifiedDiffLine.parse(normalized), linesPerChunk: linesPerChunk)
    }
}

/// Top-level Markdown block chunking for progressive `LazyVStack` file previews (PM-493).
///
/// Parses Markdown off the main thread, groups consecutive standalone images into galleries, and
/// splits oversized fenced code blocks or multi-line paragraphs so no single row stalls a frame.
public enum WorkspaceMarkdownChunking {
    /// Only truly oversized non-diagram code blocks (e.g. multi-hundred-line dumps) are split so
    /// normal fenced code blocks retain a single card/Copy button and `HCCodeFold` folding.
    public static let maxCodeChunkLines = 200
    public static let maxParagraphChunkBytes = 4_096

    public struct MarkdownChunk: Identifiable, Equatable, Sendable {
        public enum Content: Equatable, Sendable {
            case block(MarkdownBlock)
            case imageGallery([MarkdownBlock])
        }

        public let id: Int
        public let content: Content
        public let listDepth: Int

        public init(id: Int, content: Content, listDepth: Int = 0) {
            self.id = id
            self.content = content
            self.listDepth = listDepth
        }
    }

    public static func chunk(_ markdown: String) -> [MarkdownChunk] {
        guard !markdown.isEmpty else { return [] }
        let blocks = MarkdownReader.parse(markdown, cacheResult: false)
        let hasListItems = blocks.contains {
            switch $0 {
            case .bullet, .numbered, .task: return true
            default: return false
            }
        }
        let listDepths = hasListItems ? MarkdownReader.listDepths(markdown, cacheResult: false) : [:]

        var chunks: [MarkdownChunk] = []
        chunks.reserveCapacity(blocks.count)
        var imageRun: [MarkdownBlock] = []

        func flushImages() {
            if imageRun.count >= 2 {
                chunks.append(MarkdownChunk(id: chunks.count, content: .imageGallery(imageRun)))
            } else if let single = imageRun.first {
                chunks.append(MarkdownChunk(id: chunks.count, content: .block(single)))
            }
            imageRun.removeAll(keepingCapacity: true)
        }

        for block in blocks {
            if case .image = block {
                imageRun.append(block)
                continue
            }
            flushImages()
            let depth = listDepths[block.id] ?? 0
            switch block {
            case let .codeBlock(_, language, code):
                let firstToken = language
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(whereSeparator: \.isWhitespace)
                    .first?
                    .lowercased()
                let isMermaid = firstToken == "mermaid"
                let lines = isMermaid ? [] : WorkspaceTextChunking.splitLines(code)
                if !isMermaid, lines.count > maxCodeChunkLines {
                    var offset = 0
                    while offset < lines.count {
                        let end = min(offset + maxCodeChunkLines, lines.count)
                        let slice = lines[offset..<end].joined(separator: "\n")
                        let chunkID = chunks.count
                        chunks.append(
                            MarkdownChunk(
                                id: chunkID,
                                content: .block(.codeBlock(id: chunkID, language: language, code: slice)),
                                listDepth: 0
                            )
                        )
                        offset = end
                    }
                } else {
                    chunks.append(MarkdownChunk(id: chunks.count, content: .block(block), listDepth: 0))
                }
            case let .paragraph(_, text) where text.utf8.count > maxParagraphChunkBytes:
                let pieces = splitOversizedParagraph(text, maxBytes: maxParagraphChunkBytes)
                for piece in pieces {
                    let chunkID = chunks.count
                    chunks.append(
                        MarkdownChunk(
                            id: chunkID,
                            content: .block(.paragraph(id: chunkID, text: piece)),
                            listDepth: 0
                        )
                    )
                }
            default:
                chunks.append(MarkdownChunk(id: chunks.count, content: .block(block), listDepth: depth))
            }
        }
        flushImages()
        return chunks
    }

    private static func splitOversizedParagraph(_ text: String, maxBytes: Int) -> [String] {
        let lines = WorkspaceTextChunking.splitLines(text)
        guard lines.count > 1 else { return [text] }
        var pieces: [String] = []
        var current: [String] = []
        var currentBytes = 0
        for line in lines {
            let lineBytes = line.utf8.count
            let separatorBytes = current.isEmpty ? 0 : 1
            if !current.isEmpty && currentBytes + separatorBytes + lineBytes > maxBytes {
                pieces.append(current.joined(separator: "\n"))
                current.removeAll(keepingCapacity: true)
                currentBytes = 0
            }
            currentBytes += (current.isEmpty ? 0 : 1) + lineBytes
            current.append(line)
        }
        if !current.isEmpty {
            pieces.append(current.joined(separator: "\n"))
        }
        return pieces
    }
}

/// Pure scroll-phase text-selection state machine for large previews (PM-493).
///
/// - Small files keep `textSelection(.enabled)` permanently with zero delay.
/// - Large files disable block-level `textSelection` while scrolling and restore it once the
///   scroll view has been `.idle` for `idleRestoreDelayMilliseconds` (200 ms).
/// - Resuming scrolling before the 200 ms timer fires invalidates the pending generation so
///   selection never flips on mid-fling.
public enum WorkspacePreviewScrollSelectionPolicy {
    public static let largeTextByteThreshold = 8_192
    public static let largeTextLineThreshold = 80
    public static let largeMarkdownBlockThreshold = 20
    public static let idleRestoreDelayMilliseconds = 200

    public enum ScrollActivity: Equatable, Sendable {
        case idle
        case moving
    }

    public struct State: Equatable, Sendable {
        public let defersSelectionDuringScroll: Bool
        public private(set) var activity: ScrollActivity = .idle
        public private(set) var selectionEnabled: Bool = true
        public private(set) var restoreGeneration: UInt64 = 0

        public init(defersSelectionDuringScroll: Bool) {
            self.defersSelectionDuringScroll = defersSelectionDuringScroll
        }

        public static func forText(_ content: String, lineCount: Int) -> State {
            let isLarge = content.utf8.count >= largeTextByteThreshold || lineCount >= largeTextLineThreshold
            return State(defersSelectionDuringScroll: isLarge)
        }

        public static func forMarkdown(_ content: String, chunkCount: Int) -> State {
            let isLarge = content.utf8.count >= largeTextByteThreshold || chunkCount >= largeMarkdownBlockThreshold
            return State(defersSelectionDuringScroll: isLarge)
        }

        public static func forDiff(lineCount: Int) -> State {
            State(defersSelectionDuringScroll: lineCount >= largeTextLineThreshold)
        }

        /// Processes a scroll activity transition. Returns a non-nil `generation` token when the
        /// caller should schedule the 200 ms idle-restore timer.
        @discardableResult
        public mutating func handleScrollActivity(_ next: ScrollActivity) -> UInt64? {
            guard defersSelectionDuringScroll else {
                activity = next
                selectionEnabled = true
                return nil
            }
            switch next {
            case .moving:
                activity = .moving
                selectionEnabled = false
                restoreGeneration &+= 1
                return nil
            case .idle:
                activity = .idle
                guard !selectionEnabled else { return nil }
                restoreGeneration &+= 1
                return restoreGeneration
            }
        }

        /// Applies the 200 ms idle-restore timer callback. Returns `true` iff selection was restored.
        @discardableResult
        public mutating func handleIdleRestoreElapsed(generation: UInt64) -> Bool {
            guard defersSelectionDuringScroll,
                  activity == .idle,
                  restoreGeneration == generation else {
                return false
            }
            selectionEnabled = true
            return true
        }
    }
}
