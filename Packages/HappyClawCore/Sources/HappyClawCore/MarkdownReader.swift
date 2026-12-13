import Foundation
import HappyClawKit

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
    /// A line holding only `![alt](source)`; `source` is a workspace-relative path or http(s) URL.
    case image(id: Int, alt: String, source: MarkdownImageSource)
    public var id: Int {
        switch self {
        case .heading(let id, _, _), .bullet(let id, _), .task(let id, _, _), .numbered(let id, _, _),
             .blockquote(let id, _), .table(let id, _, _), .codeBlock(let id, _, _), .math(let id, _), .divider(let id), .paragraph(let id, _),
             .image(let id, _, _): return id
        }
    }
}
/// Where a Markdown image's bytes come from.
public enum MarkdownImageSource: Sendable, Equatable, Hashable {
    case remote(URL)
    /// Normalized workspace-relative path (no leading `./` or `/`, never contains `..`).
    case workspace(String)

    /// Accepts http(s) URLs and workspace-relative paths; rejects other schemes, `..` and empty paths.
    public static func resolve(_ raw: String) -> MarkdownImageSource? {
        var value = raw.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("<"), value.hasSuffix(">") { value = String(value.dropFirst().dropLast()) }
        guard !value.isEmpty else { return nil }
        let lower = value.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            guard let url = URL(string: value) ?? URL(string: value.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""),
                  url.host?.isEmpty == false else { return nil }
            return .remote(url)
        }
        // Only a leading scheme is refused (data:, file:, javascript:, ...); `12:00.png` is a name.
        if value.range(of: #"^[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression) != nil { return nil }
        // Strip query / fragment before decoding so an encoded `%3F` stays part of the file name.
        if let cut = value.firstIndex(where: { $0 == "?" || $0 == "#" }) { value = String(value[..<cut]) }
        let decoded = value.removingPercentEncoding
        var path = decoded ?? value
        if path.range(of: #"^/*[A-Za-z][A-Za-z0-9+.-]*:"#, options: .regularExpression) != nil { return nil } // after decoding too
        // Backslashes and control characters (NUL included) never belong in a workspace path.
        if path.unicodeScalars.contains(where: { $0 == "\\" || $0.value < 0x20 || $0.value == 0x7F }) { return nil }
        // A "%" surviving a successful decode means double encoding; refuse rather than let a server
        // decode it again. An undecodable value (`100%.png`) is a literal name and is kept.
        if decoded != nil, decoded != value, path.contains("%") { return nil }
        while path.hasPrefix("./") { path.removeFirst(2) }
        while path.hasPrefix("/") { path.removeFirst() }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !parts.isEmpty, !parts.contains("..") else { return nil }
        return .workspace(parts.filter { $0 != "." }.joined(separator: "/"))
    }
}

public enum MarkdownReader {
    private static let imageLineRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"^!\[([^\]\n]*)\]\(\s*(<[^>\n]+>|(?:[^\s()]|\([^\s()]*\))+)(?:\s+"[^"\n]*")?\s*\)$"#
    )

    /// Parses a line that consists of exactly one Markdown image.
    public static func imageReference(_ line: String) -> (alt: String, source: MarkdownImageSource)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("!["), trimmed.hasSuffix(")"), let regex = imageLineRegex else { return nil }
        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        guard let match = regex.firstMatch(in: trimmed, range: range),
              let altRange = Range(match.range(at: 1), in: trimmed),
              let srcRange = Range(match.range(at: 2), in: trimmed),
              let source = MarkdownImageSource.resolve(String(trimmed[srcRange])) else { return nil }
        return (String(trimmed[altRange]), source)
    }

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
    private static let inlineMathRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<!\\)\$[^$\n]+\$|\\\(.+?\\\)"#
    )

    public static func containsInlineMath(_ text: String) -> Bool {
        guard hasInlineMathMarker(text), let regex = inlineMathRegex else {
            return false
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }
    /// Whether `text` holds a `$` or a `\(` at all, by a byte scan. `String.contains("$")`
    /// resolved to Foundation's `range(of:)`, which walks CJK text character by character with
    /// compare options: the hang watchdog caught it as the top frame of a 320 ms row measurement,
    /// since every paragraph's `body` asks this.
    static func hasInlineMathMarker(_ text: String) -> Bool {
        var previousWasBackslash = false
        for byte in text.utf8 {
            if byte == UInt8(ascii: "$") { return true }
            if previousWasBackslash, byte == UInt8(ascii: "(") { return true }
            previousWasBackslash = byte == UInt8(ascii: "\\")
        }
        return false
    }

    static let parsed = TextMemo<[MarkdownBlock]>()
    public static var cachedEntryCount: Int { parsed.count }
    public static func parse(_ content: String, cacheResult: Bool = true) -> [MarkdownBlock] {
        guard cacheResult else { return parseUncached(content) }
        return parsed.value(for: content) { parseUncached(content) }
    }
    private static func parseUncached(_ content: String) -> [MarkdownBlock] {
        HCPerf.measure(.markdownParse) {
            let lines = content.components(separatedBy: "\n")
            return parseSpans(lines, from: 0, firstID: 0).map(\.block)
        }
    }

    /// One parsed block and the input its parse depended on.
    struct BlockSpan: Sendable, Equatable {
        let block: MarkdownBlock
        /// Line where the scan for the next block starts.
        let endLine: Int
        /// Highest line index read while deciding this block; `lines.count` when the block ran
        /// into the end of the input (an unclosed fence, a paragraph at the end, ...).
        let lastConsultedLine: Int
    }

    /// Parses `lines[startLine...]`, numbering blocks from `firstID`.
    ///
    /// The scan carries no state between blocks except the line index and the block count, so
    /// resuming at a block boundary yields exactly what a parse from the top would.
    static func parseSpans(_ lines: [String], from startLine: Int, firstID: Int) -> [BlockSpan] {
        var spans: [BlockSpan] = [], index = startLine, consulted = startLine
        func raw(_ i: Int) -> String { consulted = max(consulted, i); return lines[i] }
        func trimmed(_ i: Int) -> String { raw(i).trimmingCharacters(in: .whitespacesAndNewlines) }
        // Bounds checks count as reads: a block that stopped at the end of the input may grow.
        func has(_ i: Int) -> Bool { consulted = max(consulted, i); return i < lines.count }
        func emit(_ block: MarkdownBlock) {
            spans.append(BlockSpan(block: block, endLine: index, lastConsultedLine: consulted))
        }
        func numbered(_ line: String) -> (String, String)? {
            guard let dot = line.firstIndex(of: "."), !line[..<dot].isEmpty, line[..<dot].allSatisfy(\.isNumber), line[dot...].hasPrefix(". ") else { return nil }
            return (String(line[..<dot]), String(line[line.index(dot, offsetBy: 2)...]))
        }
        func startsBlock(_ i: Int) -> Bool {
            let s = trimmed(i)
            return s.isEmpty || s.hasPrefix("#") || s.hasPrefix(">") || s.hasPrefix("```") || s.hasPrefix("~~~") || s.hasPrefix("- ") || s.hasPrefix("* ") || s.hasPrefix("+ ") || s.hasPrefix("$$") || s == "\\[" || isDivider(s) || numbered(s) != nil || (s.hasPrefix("![") && imageReference(s) != nil) || (has(i + 1) && tableSeparator(trimmed(i + 1)))
        }
        while index < lines.count {
            consulted = index
            let line = trimmed(index), id = firstID + spans.count
            if line.isEmpty { index += 1; continue }
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                let marker = String(line.prefix(while: { $0 == line.first! }))
                let language = String(line.dropFirst(marker.count)).trimmingCharacters(in: .whitespaces)
                index += 1; var code: [String] = []
                while has(index), !trimmed(index).hasPrefix(marker) { code.append(raw(index)); index += 1 }
                if has(index) { index += 1 }
                emit(.codeBlock(id: id, language: language, code: code.joined(separator: "\n"))); continue
            }
            if line.hasPrefix("$$") || line == "\\[" {
                let closing = line == "\\[" ? "\\]" : "$$"
                if line.hasPrefix("$$") && line.count > 4 && line.hasSuffix("$$") {
                    let source = raw(index); index += 1
                    emit(.math(id: id, source: source)); continue
                }
                var source = [raw(index)]
                var scan = index + 1
                var foundClosing = false
                while has(scan) {
                    let next = trimmed(scan); source.append(raw(scan)); scan += 1
                    if next.hasSuffix(closing) { foundClosing = true; break }
                }
                if foundClosing {
                    index = scan
                    emit(.math(id: id, source: source.joined(separator: "\n"))); continue
                }
                // Unclosed `$$` / `\[` mid-stream: render as plain paragraph so trailing lines never flicker.
            }
            if isDivider(line) { index += 1; emit(.divider(id: id)); continue }
            if has(index + 1), tableSeparator(trimmed(index + 1)), line.contains("|") {
                let headers = tableCells(line); var rows: [[String]] = []; index += 2
                while has(index), !trimmed(index).isEmpty, trimmed(index).contains("|") {
                    let cells = tableCells(trimmed(index))
                    rows.append(Array((cells + Array(repeating: "", count: headers.count)).prefix(headers.count))); index += 1
                }
                emit(.table(id: id, headers: headers, rows: rows)); continue
            }
            if line.hasPrefix(">") {
                var quote: [String] = []
                while has(index), trimmed(index).hasPrefix(">") {
                    let text = String(trimmed(index).dropFirst()); quote.append(text.hasPrefix(" ") ? String(text.dropFirst()) : text); index += 1
                }
                emit(.blockquote(id: id, text: quote.joined(separator: "\n"))); continue
            }
            let hashes = line.prefix(while: { $0 == "#" }).count
            if (1...6).contains(hashes), line.dropFirst(hashes).hasPrefix(" ") {
                index += 1; emit(.heading(id: id, level: hashes, text: String(line.dropFirst(hashes + 1)))); continue
            }
            if ["- ", "* ", "+ ", "• "].contains(String(line.prefix(2))) {
                let value = String(line.dropFirst(2))
                index += 1
                if value.hasPrefix("[ ] ") || value.lowercased().hasPrefix("[x] ") {
                    emit(.task(id: id, checked: value.lowercased().hasPrefix("[x]"), text: String(value.dropFirst(4))))
                } else { emit(.bullet(id: id, text: value)) }
                continue
            }
            if let (number, text) = numbered(line) { index += 1; emit(.numbered(id: id, index: number, text: text)); continue }
            if let image = imageReference(line) { index += 1; emit(.image(id: id, alt: image.alt, source: image.source)); continue }
            var paragraph = [raw(index)]; index += 1
            while has(index), !startsBlock(index) { paragraph.append(raw(index)); index += 1 }
            emit(.paragraph(id: id, text: paragraph.joined(separator: "\n")))
        }
        return spans
    }
}
