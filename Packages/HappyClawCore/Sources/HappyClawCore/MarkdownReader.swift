import Foundation

public enum MarkdownBlock: Sendable, Equatable, Identifiable {
    case heading(id: Int, level: Int, text: String)
    case bullet(id: Int, text: String)
    case task(id: Int, checked: Bool, text: String)
    case numbered(id: Int, index: String, text: String)
    case blockquote(id: Int, text: String)
    case table(id: Int, headers: [String], rows: [[String]])
    case codeBlock(id: Int, language: String, code: String)
    case math(id: Int, source: String)
    case divider(id: Int)
    case paragraph(id: Int, text: String)
    public var id: Int {
        switch self {
        case .heading(let id, _, _), .bullet(let id, _), .task(let id, _, _), .numbered(let id, _, _),
             .blockquote(let id, _), .table(let id, _, _), .codeBlock(let id, _, _), .math(let id, _), .divider(let id), .paragraph(let id, _): return id
        }
    }
}
public enum MarkdownReader {
    public static func tableCells(_ raw: String) -> [String] {
        var line = raw.trimmingCharacters(in: .whitespaces)
        if line.hasPrefix("|") { line.removeFirst() }
        if line.hasSuffix("|"), !line.hasSuffix("\\|") { line.removeLast() }
        var cells: [String] = [], cell = "", escaped = false, inCode = false
        for char in line {
            if escaped {
                if char != "|", char != "\\" { cell.append("\\") }
                cell.append(char); escaped = false; continue
            }
            if char == "\\" { escaped = true; continue }
            if char == "`" { inCode.toggle() }
            if char == "|", !inCode { cells.append(cell.trimmingCharacters(in: .whitespaces)); cell = "" }
            else { cell.append(char) }
        }
        if escaped { cell.append("\\") }
        cells.append(cell.trimmingCharacters(in: .whitespaces))
        return cells
    }
    private static func tableSeparator(_ line: String) -> Bool {
        let cells = tableCells(line)
        return !cells.isEmpty && cells.allSatisfy {
            let value = $0.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return value.count >= 3 && value.allSatisfy { $0 == "-" }
        }
    }
    public static func isDivider(_ line: String) -> Bool {
        let chars = line.filter { !$0.isWhitespace }
        return chars.count >= 3 && (chars.allSatisfy { $0 == "-" } || chars.allSatisfy { $0 == "*" } || chars.allSatisfy { $0 == "_" })
    }
    public static func containsInlineMath(_ text: String) -> Bool {
        text.range(of: #"(?<!\\)\$[^$\n]+\$|\\\(.+?\\\)"#, options: .regularExpression) != nil
    }
    private static let parsed = TextMemo<[MarkdownBlock]>()
    public static func parse(_ content: String) -> [MarkdownBlock] {
        parsed.value(for: content) { parseUncached(content) }
    }
    private static func parseUncached(_ content: String) -> [MarkdownBlock] {
        let lines = content.components(separatedBy: "\n")
        var blocks: [MarkdownBlock] = [], index = 0
        func trimmed(_ i: Int) -> String { lines[i].trimmingCharacters(in: .whitespacesAndNewlines) }
        func numbered(_ line: String) -> (String, String)? {
            guard let dot = line.firstIndex(of: "."), !line[..<dot].isEmpty, line[..<dot].allSatisfy(\.isNumber), line[dot...].hasPrefix(". ") else { return nil }
            return (String(line[..<dot]), String(line[line.index(dot, offsetBy: 2)...]))
        }
        func startsBlock(_ i: Int) -> Bool {
            let s = trimmed(i)
            return s.isEmpty || s.hasPrefix("#") || s.hasPrefix(">") || s.hasPrefix("```") || s.hasPrefix("~~~") || s.hasPrefix("- ") || s.hasPrefix("* ") || s.hasPrefix("+ ") || s.hasPrefix("$$") || s == "\\[" || isDivider(s) || numbered(s) != nil || (i + 1 < lines.count && tableSeparator(trimmed(i + 1)))
        }
        while index < lines.count {
            let line = trimmed(index), id = blocks.count
            if line.isEmpty { index += 1; continue }
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                let marker = String(line.prefix(while: { $0 == line.first! }))
                let language = String(line.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
                index += 1; var code: [String] = []
                while index < lines.count, !trimmed(index).hasPrefix(marker) { code.append(lines[index]); index += 1 }
                if index < lines.count { index += 1 }
                blocks.append(.codeBlock(id: id, language: language, code: code.joined(separator: "\n"))); continue
            }
            if line.hasPrefix("$$") || line == "\\[" {
                let closing = line == "\\[" ? "\\]" : "$$"
                if line.hasPrefix("$$") && line.count > 4 && line.hasSuffix("$$") {
                    blocks.append(.math(id: id, source: lines[index])); index += 1; continue
                }
                var source = [lines[index]]
                var scan = index + 1
                var foundClosing = false
                while scan < lines.count {
                    let next = trimmed(scan); source.append(lines[scan]); scan += 1
                    if next.hasSuffix(closing) { foundClosing = true; break }
                }
                if foundClosing {
                    index = scan
                    blocks.append(.math(id: id, source: source.joined(separator: "\n"))); continue
                }
                // Unclosed `$$` / `\[` mid-stream: render as plain paragraph so trailing lines never flicker.
            }
            if isDivider(line) { blocks.append(.divider(id: id)); index += 1; continue }
            if index + 1 < lines.count, tableSeparator(trimmed(index + 1)), line.contains("|") {
                let headers = tableCells(line); var rows: [[String]] = []; index += 2
                while index < lines.count, !trimmed(index).isEmpty, trimmed(index).contains("|") {
                    let cells = tableCells(trimmed(index))
                    rows.append(Array((cells + Array(repeating: "", count: headers.count)).prefix(headers.count))); index += 1
                }
                blocks.append(.table(id: id, headers: headers, rows: rows)); continue
            }
            if line.hasPrefix(">") {
                var quote: [String] = []
                while index < lines.count, trimmed(index).hasPrefix(">") {
                    let text = String(trimmed(index).dropFirst()); quote.append(text.hasPrefix(" ") ? String(text.dropFirst()) : text); index += 1
                }
                blocks.append(.blockquote(id: id, text: quote.joined(separator: "\n"))); continue
            }
            let hashes = line.prefix(while: { $0 == "#" }).count
            if (1...6).contains(hashes), line.dropFirst(hashes).hasPrefix(" ") {
                blocks.append(.heading(id: id, level: hashes, text: String(line.dropFirst(hashes + 1)))); index += 1; continue
            }
            if ["- ", "* ", "+ ", "• "].contains(String(line.prefix(2))) {
                let value = String(line.dropFirst(2))
                if value.hasPrefix("[ ] ") || value.lowercased().hasPrefix("[x] ") {
                    blocks.append(.task(id: id, checked: value.lowercased().hasPrefix("[x]"), text: String(value.dropFirst(4))))
                } else { blocks.append(.bullet(id: id, text: value)) }
                index += 1; continue
            }
            if let (number, text) = numbered(line) { blocks.append(.numbered(id: id, index: number, text: text)); index += 1; continue }
            var paragraph = [lines[index]]; index += 1
            while index < lines.count, !startsBlock(index) { paragraph.append(lines[index]); index += 1 }
            blocks.append(.paragraph(id: id, text: paragraph.joined(separator: "\n")))
        }
        return blocks
    }
}
