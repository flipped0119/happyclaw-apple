import Foundation

extension MarkdownReader {
    /// Deepest nesting level reported; deeper items are drawn at this level.
    public static let maxListDepth = 6

    static let listDepthsCache = TextMemo<[Int: Int]>()

    /// Nesting level of each list item (bullet, numbered, task) in `content`, keyed by block id:
    /// 0 for a top-level item, one more for each enclosing item whose marker sits left of it.
    ///
    /// The block parser trims each line, so the items themselves carry no indentation; this
    /// re-reads the raw line of every item. Any other block ends the list. Block ids match
    /// `parse(content)`.
    public static func listDepths(_ content: String, cacheResult: Bool = true) -> [Int: Int] {
        guard cacheResult else {
            let lines = content.components(separatedBy: "\n")
            return listDepths(lines: lines, spans: parseSpans(lines, from: 0, firstID: 0))
        }
        return listDepthsCache.value(for: content) {
            let lines = content.components(separatedBy: "\n")
            return listDepths(lines: lines, spans: parseSpans(lines, from: 0, firstID: 0))
        }
    }

    static func listDepths(lines: [String], spans: [BlockSpan]) -> [Int: Int] {
        var depths: [Int: Int] = [:]
        // Indent columns of the items enclosing the next one, outermost first.
        var open: [Int] = []
        for span in spans {
            switch span.block {
            case .bullet(let id, _), .task(let id, _, _), .numbered(let id, _, _):
                // A list item is always the one line before `endLine`.
                let lineIndex = span.endLine - 1
                let indent = lines.indices.contains(lineIndex) ? indentColumns(lines[lineIndex]) : 0
                while let last = open.last, last >= indent { open.removeLast() }
                depths[id] = min(open.count, maxListDepth)
                open.append(indent)
            case .image:
                // An image extracted from a list item or indented inside a list keeps the enclosing list stack.
                continue
            case .paragraph, .codeBlock:
                // An indented continuation paragraph or code block inside a list keeps the enclosing stack.
                let lineIndex = span.endLine - 1
                let indent = lines.indices.contains(lineIndex) ? indentColumns(lines[lineIndex]) : 0
                if let outer = open.first, indent > outer {
                    continue
                }
                open.removeAll()
            default:
                open.removeAll()
            }
        }
        return depths
    }

    /// Leading whitespace width in columns; a tab advances to the next multiple of 4.
    static func indentColumns(_ line: String) -> Int {
        var columns = 0
        for character in line {
            if character == " " { columns += 1 } else if character == "\t" { columns += 4 - columns % 4 } else { break }
        }
        return columns
    }
}
