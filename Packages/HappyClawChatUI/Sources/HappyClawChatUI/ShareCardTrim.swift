import CoreGraphics
import HappyClawCore

/// Bounds the text a share card lays out (pure, unit-tested).
///
/// Dropping the blocks past `HCShareCardLayout.maxBodyHeight` is not enough on its own: one
/// paragraph or code block can hold the whole reply, and the card lays it out on the main actor
/// for the preview, every measurement and every band. So no block keeps more than
/// `maxBlockBytes` of text, and the block that crosses the cut keeps only about what shows.
public enum HCShareCardTrim {
    /// Most UTF-8 bytes of text one block keeps; a longer block is cut and ends the card.
    public static let maxBlockBytes = 32 * 1024
    public static let ellipsis = "…"

    /// UTF-8 bytes of a block's text (cells for a table, source for code and math).
    public static func textBytes(_ block: MarkdownBlock) -> Int {
        switch block {
        case .heading(_, _, let text), .paragraph(_, let text), .bullet(_, let text), .task(_, _, let text),
             .numbered(_, _, let text), .blockquote(_, let text), .alert(_, _, let text): text.utf8.count
        case .details(_, let summary, let body): summary.utf8.count + body.utf8.count
        case .codeBlock(_, _, let code): code.utf8.count
        case .math(_, let source): source.utf8.count
        case .table(_, let headers, let rows, _): bytes(headers) + rows.reduce(0) { $0 + bytes($1) }
        case .divider, .image: 0
        }
    }

    /// `block` with at most about `maxBytes` of text (plus an ellipsis), and whether it was cut.
    public static func trim(_ block: MarkdownBlock, maxBytes: Int) -> (block: MarkdownBlock, cut: Bool) {
        guard textBytes(block) > maxBytes else { return (block, false) }
        let budget = max(0, maxBytes)
        let trimmed: MarkdownBlock = switch block {
        case .heading(let id, let level, let text): .heading(id: id, level: level, text: cut(text, budget))
        case .paragraph(let id, let text): .paragraph(id: id, text: cut(text, budget))
        case .bullet(let id, let text): .bullet(id: id, text: cut(text, budget))
        case .task(let id, let checked, let text): .task(id: id, checked: checked, text: cut(text, budget))
        case .numbered(let id, let index, let text): .numbered(id: id, index: index, text: cut(text, budget))
        case .blockquote(let id, let text): .blockquote(id: id, text: cut(text, budget))
        case .alert(let id, let kind, let text): .alert(id: id, kind: kind, text: cut(text, budget))
        case .details(let id, let summary, let body):
            if summary.utf8.count >= budget {
                .details(id: id, summary: cut(summary, budget), body: "")
            } else {
                .details(id: id, summary: summary, body: cut(body, budget - summary.utf8.count))
            }
        case .codeBlock(let id, let language, let code):
            .codeBlock(id: id, language: language, code: prefix(code, maxBytes: budget) + "\n" + ellipsis)
        case .math(let id, let source): .math(id: id, source: cut(source, budget))
        case .table(let id, let headers, let rows, let alignments):
            if bytes(headers) > budget {
                .table(id: id, headers: headers.map { cut($0, budget / max(1, headers.count)) }, rows: [], alignments: alignments)
            } else {
                .table(id: id, headers: headers, rows: trimRows(rows, headers: headers, budget: budget), alignments: alignments)
            }
        case .divider, .image: block
        }
        return (trimmed, true)
    }

    /// The blocks with none over `maxBytes`; the first block that had to be cut ends the list,
    /// since what follows it would read as if nothing were missing.
    public static func capped(_ blocks: [MarkdownBlock], maxBytes: Int = maxBlockBytes) -> (blocks: [MarkdownBlock], cut: Bool) {
        var result: [MarkdownBlock] = []
        for block in blocks {
            let trimmed = trim(block, maxBytes: maxBytes)
            result.append(trimmed.block)
            if trimmed.cut { return (result, true) }
        }
        return (result, false)
    }

    /// A generous estimate of the text bytes that fill `height` at `width`: lines no shorter than
    /// `minLineHeight` (the code font's), a few lines of slack, and at most `maxBytesPerPoint`
    /// bytes per point of line (a narrow Latin letter at the smallest text size is about 0.3; CJK
    /// text about 0.2). Over-estimating only lays out text the cut hides; under-estimating would
    /// end the block a little above the cut, under the fade.
    public static func bytesFilling(height: CGFloat, width: CGFloat, minLineHeight: CGFloat = 14,
                             maxBytesPerPoint: CGFloat = 0.35) -> Int {
        guard height.isFinite, width.isFinite else { return maxBlockBytes }
        let lines = (max(0, height) / minLineHeight).rounded(.up) + 4
        let perLine = (max(1, width) * maxBytesPerPoint).rounded(.up)
        return Int(min(CGFloat(maxBlockBytes), lines * perLine))
    }

    /// The longest prefix of `text` within `maxBytes` UTF-8 bytes, ending on a whole character.
    public static func prefix(_ text: String, maxBytes: Int) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var used = 0
        var end = text.startIndex
        for character in text {
            let size = character.utf8.count
            guard used + size <= maxBytes else { break }
            used += size
            end = text.index(after: end)
        }
        return String(text[..<end])
    }

    private static func cut(_ text: String, _ budget: Int) -> String { prefix(text, maxBytes: budget) + ellipsis }

    private static func bytes(_ cells: [String]) -> Int { cells.reduce(0) { $0 + $1.utf8.count } }

    /// Whole rows within the budget; when not even one fits, the first row with its cells cut.
    private static func trimRows(_ rows: [[String]], headers: [String], budget: Int) -> [[String]] {
        let available = max(0, budget - bytes(headers))
        var kept: [[String]] = []
        var used = 0
        for row in rows {
            let size = bytes(row)
            guard used + size <= available else { break }
            used += size
            kept.append(row)
        }
        if kept.isEmpty, let first = rows.first {
            let perCell = available / max(1, first.count)
            kept = [first.map { prefix($0, maxBytes: perCell) + ($0.utf8.count > perCell ? ellipsis : "") }]
        }
        return kept
    }
}
