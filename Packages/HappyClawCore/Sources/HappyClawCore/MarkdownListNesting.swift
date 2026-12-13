import Foundation

extension MarkdownReader {
    /// Deepest nesting level reported; deeper items are drawn at this level.
    public static let maxListDepth = 6

    /// Nesting level of each list item (bullet, numbered, task) in `content`, keyed by block id:
    /// 0 for a top-level item, one more for each enclosing item whose marker sits left of it.
    ///
    /// The block parser trims each line, so the items themselves carry no indentation; this
    /// re-reads the raw line of every item. Any other block ends the list. Block ids match
    /// `parse(content)`.
    public static func listDepths(_ content: String) -> [Int: Int] {
        let lines = content.components(separatedBy: "\n")
        var depths: [Int: Int] = [:]
        // Indent columns of the items enclosing the next one, outermost first.
        var open: [Int] = []
        for span in parseSpans(lines, from: 0, firstID: 0) {
            switch span.block {
            case .bullet(let id, _), .task(let id, _, _), .numbered(let id, _, _):
                // A list item is always the one line before `endLine`.
                let lineIndex = span.endLine - 1
                let indent = lines.indices.contains(lineIndex) ? indentColumns(lines[lineIndex]) : 0
                while let last = open.last, last >= indent { open.removeLast() }
                depths[id] = min(open.count, maxListDepth)
                open.append(indent)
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
