import Foundation
import HappyClawKit

public enum MarkdownTableAlignment: String, Sendable, Equatable {
    case leading
    case center
    case trailing

    public static func parse(separatorCell raw: String) -> MarkdownTableAlignment {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        let hasLeading = trimmed.hasPrefix(":")
        let hasTrailing = trimmed.hasSuffix(":")
        if hasLeading && hasTrailing { return .center }
        if hasTrailing { return .trailing }
        return .leading
    }

    public var markdownSeparator: String {
        switch self {
        case .leading: "---"
        case .center: ":---:"
        case .trailing: "---:"
        }
    }
}

public enum MarkdownBlock: Sendable, Equatable, Identifiable {
    case heading(id: Int, level: Int, text: String)
    case bullet(id: Int, text: String)
    case task(id: Int, checked: Bool, text: String)
    case numbered(id: Int, index: String, text: String)
    case blockquote(id: Int, text: String)
    case alert(id: Int, kind: HCMarkdownAlertKind, text: String)
    case details(id: Int, summary: String, body: String)
    case table(id: Int, headers: [String], rows: [[String]], alignments: [MarkdownTableAlignment] = [])
    case codeBlock(id: Int, language: String, code: String)
    case math(id: Int, source: String)
    case divider(id: Int)
    case paragraph(id: Int, text: String)
    /// A line holding only `![alt](source)`; `source` is a workspace-relative path or http(s) URL.
    case image(id: Int, alt: String, source: MarkdownImageSource)
    public var id: Int {
        switch self {
        case .heading(let id, _, _), .bullet(let id, _), .task(let id, _, _), .numbered(let id, _, _),
             .blockquote(let id, _), .alert(let id, _, _), .details(let id, _, _), .table(let id, _, _, _),
             .codeBlock(let id, _, _), .math(let id, _), .divider(let id), .paragraph(let id, _),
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
        if path == "/workspace/group" { return nil }
        if path.hasPrefix("/workspace/group/") {
            path.removeFirst("/workspace/group/".count)
        }
        while path.hasPrefix("./") { path.removeFirst(2) }
        while path.hasPrefix("/") { path.removeFirst() }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !parts.contains("..") else { return nil }
        let normalizedParts = parts.filter { $0 != "." }
        guard !normalizedParts.isEmpty else { return nil }
        return .workspace(normalizedParts.joined(separator: "/"))
    }
}

public enum MarkdownReader {
    /// Parses a line that consists of exactly one Markdown image.
    public static func imageReference(_ line: String) -> (alt: String, source: MarkdownImageSource)? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("![") else { return nil }
        let extracted = MarkdownImageExtractor.extract(from: trimmed)
        guard extracted.cleanedText.isEmpty, extracted.images.count == 1, let first = extracted.images.first else {
            return nil
        }
        return (first.alt, first.source)
    }

    private static func hasEscapedTrailingPipe(_ line: String) -> Bool {
        guard line.hasSuffix("|") else { return false }
        var backslashes = 0
        var idx = line.index(before: line.endIndex)
        while idx > line.startIndex {
            idx = line.index(before: idx)
            if line[idx] == "\\" {
                backslashes += 1
            } else {
                break
            }
        }
        return backslashes % 2 == 1
    }

    public static func tableCells(_ raw: String) -> [String] {
        var line = raw.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return [] }
        if line.hasPrefix("|") { line.removeFirst() }
        if line.hasSuffix("|"), !hasEscapedTrailingPipe(line) { line.removeLast() }
        let chars = Array(line)
        let n = chars.count
        var cells: [String] = []
        var cell = ""
        var i = 0
        while i < n {
            let char = chars[i]
            if char == "\\", i + 1 < n {
                let next = chars[i + 1]
                if next != "|", next != "\\" { cell.append("\\") }
                cell.append(next)
                i += 2
                continue
            }
            if char == "`" {
                // Match balanced backtick runs (e.g. ``a | b``); an unclosed backtick is literal.
                var runEnd = i
                while runEnd < n, chars[runEnd] == "`" { runEnd += 1 }
                let runLen = runEnd - i
                var scan = runEnd
                var closeEnd: Int?
                while scan < n {
                    if chars[scan] == "`" {
                        var end = scan
                        while end < n, chars[end] == "`" { end += 1 }
                        if end - scan == runLen { closeEnd = end; break }
                        scan = end
                    } else {
                        scan += 1
                    }
                }
                let stop = closeEnd ?? runEnd
                // GFM §4.10: `\|` inside a code span unescapes to `|` (so `a\\|b` becomes `a\|b`).
                var k = i
                while k < stop {
                    if chars[k] == "\\", k + 1 < stop, chars[k + 1] == "|" {
                        cell.append("|")
                        k += 2
                    } else {
                        cell.append(chars[k])
                        k += 1
                    }
                }
                i = stop
                continue
            }
            if char == "|" {
                cells.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
                i += 1
                continue
            }
            cell.append(char)
            i += 1
        }
        cells.append(cell.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func tableSeparatorCells(_ line: String) -> [String]? {
        guard line.contains("|"), line.contains("-") else { return nil }
        let cells = tableCells(line)
        guard !cells.isEmpty, cells.allSatisfy({ raw in
            var value = Substring(raw)
            if value.hasPrefix(":") { value = value.dropFirst() }
            if value.hasSuffix(":") { value = value.dropLast() }
            return !value.isEmpty && value.allSatisfy { $0 == "-" }
        }) else { return nil }
        return cells
    }

    private static func validTableHeaders(
        headerLine: String,
        separatorLine: String
    ) -> (headers: [String], alignments: [MarkdownTableAlignment])? {
        guard headerLine.contains("|"),
              let separatorCells = tableSeparatorCells(separatorLine) else { return nil }
        let headers = tableCells(headerLine)
        guard !headers.isEmpty, headers.count == separatorCells.count else { return nil }
        let alignments = separatorCells.map { MarkdownTableAlignment.parse(separatorCell: $0) }
        return (headers, alignments)
    }
    public static func isDivider(_ line: String) -> Bool {
        let chars = line.filter { !$0.isWhitespace }
        return chars.count >= 3 && (chars.allSatisfy { $0 == "-" } || chars.allSatisfy { $0 == "*" } || chars.allSatisfy { $0 == "_" })
    }
    /// Pandoc/KaTeX inline-math boundary rules: opening `$` cannot precede whitespace, closing `$`
    /// cannot follow whitespace or precede a digit (prevents currency false positives like `$100 to $200`).
    private static let inlineMathRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<!\\)\$(?!\s)((?:[^$\n]|(?<=\\)\$)+)(?<!\s)\$(?!\d)|\\\((.+?)\\\)"#
    )

    public static func containsInlineMath(_ text: String) -> Bool {
        guard hasInlineMathMarker(text), let regex = inlineMathRegex else {
            return false
        }
        let target = text.utf8.contains(UInt8(ascii: "`")) ? strippingInlineCodeSpans(text) : text
        guard hasInlineMathMarker(target) else { return false }
        let ns = target as NSString
        let range = NSRange(location: 0, length: ns.length)
        for match in regex.matches(in: target, options: [], range: range) {
            if match.range(at: 1).location != NSNotFound {
                return true
            }
            let parenRange = match.range(at: 2)
            if parenRange.location != NSNotFound,
               !HCTeXProseGuard.isProse(ns.substring(with: parenRange)) {
                return true
            }
        }
        return false
    }

    /// Replaces balanced inline code spans (`` `...` ``) with spaces so shell variables like
    /// `` `echo $HOME` 和 `rm -rf $TMPDIR` `` never trigger inline-math detection.
    private static func strippingInlineCodeSpans(_ text: String) -> String {
        let chars = Array(text)
        let n = chars.count
        var out = ""
        out.reserveCapacity(n)
        var i = 0
        while i < n {
            if chars[i] == "\\", i + 1 < n {
                out.append(chars[i])
                out.append(chars[i + 1])
                i += 2
                continue
            }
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
                    out.append(" ")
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

    static func splitLines(_ content: String) -> [String] {
        guard content.utf8.contains(UInt8(ascii: "\r")) else { return content.components(separatedBy: "\n") }
        let normalized = content
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        return normalized.components(separatedBy: "\n")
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

    static func needsWholeDocumentPreprocess(_ content: String) -> Bool {
        // Fast O(n) UTF-8 pre-check: both footnote definitions (`[^id]:`) and reference link
        // definitions (`[label]: url`) require `]:` somewhere in the text.
        var hasClosingBracketColon = false
        var prev: UInt8 = 0
        for byte in content.utf8 {
            if prev == UInt8(ascii: "]"), byte == UInt8(ascii: ":") {
                hasClosingBracketColon = true
                break
            }
            prev = byte
        }
        guard hasClosingBracketColon else { return false }

        // Skip fenced code blocks and balanced inline code spans so regexes like `[^a-z]` or
        // `arr[0]:` inside code never disable streaming incremental parsing.
        var activeFence: (char: Character, count: Int)?
        for rawLine in splitLines(content) {
            if let fence = activeFence {
                if HCMarkdownRegex.isClosingFence(rawLine, char: fence.char, minCount: fence.count) {
                    activeFence = nil
                }
                continue
            }
            if let opened = HCMarkdownRegex.openingFence(rawLine) {
                activeFence = opened
                continue
            }
            guard rawLine.utf8.contains(UInt8(ascii: ":")) else { continue }
            let outsideCode = rawLine.utf8.contains(UInt8(ascii: "`"))
                ? strippingInlineCodeSpans(rawLine)
                : rawLine
            guard outsideCode.contains("]:") else { continue }
            // Only lines starting with 0..3 spaces + `[` can open a footnote or reference-link definition.
            var leadingSpaces = 0
            var idx = outsideCode.startIndex
            while idx < outsideCode.endIndex, outsideCode[idx] == " ", leadingSpaces < 3 {
                leadingSpaces += 1
                idx = outsideCode.index(after: idx)
            }
            if idx < outsideCode.endIndex, outsideCode[idx] == "[" {
                return true
            }
        }
        return false
    }

    static func parseFullSpans(_ content: String) -> (lines: [String], spans: [BlockSpan]) {
        guard needsWholeDocumentPreprocess(content) else {
            let lines = splitLines(content)
            return (lines, parseSpans(lines, from: 0, firstID: 0))
        }
        let footnoteResult = HCMarkdownFootnotes.extract(content)
        let resolvedText = HCMarkdownLinkDefinitions.resolve(footnoteResult.text)
        let lines = splitLines(resolvedText)
        var spans = parseSpans(lines, from: 0, firstID: 0)
        if !footnoteResult.footnotes.isEmpty {
            let sentinelLine = lines.count
            spans.append(BlockSpan(
                block: .divider(id: spans.count),
                startLine: sentinelLine,
                endLine: sentinelLine,
                lastConsultedLine: sentinelLine
            ))
            for note in footnoteResult.footnotes {
                spans.append(BlockSpan(
                    block: .numbered(id: spans.count, index: String(note.number), text: note.body),
                    startLine: sentinelLine,
                    endLine: sentinelLine,
                    lastConsultedLine: sentinelLine
                ))
            }
        }
        return (lines, spans)
    }

    static let parsed = TextMemo<[MarkdownBlock]>()
    public static var cachedEntryCount: Int { parsed.count }
    public static func parse(_ content: String, cacheResult: Bool = true) -> [MarkdownBlock] {
        guard cacheResult else { return parseUncached(content) }
        return parsed.value(for: content) { parseUncached(content) }
    }
    private static func parseUncached(_ content: String) -> [MarkdownBlock] {
        HCPerf.measure(.markdownParse) {
            parseFullSpans(content).spans.map(\.block)
        }
    }

    /// One parsed block and the input its parse depended on.
    struct BlockSpan: Sendable, Equatable {
        let block: MarkdownBlock
        /// First line index of this block.
        let startLine: Int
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
        var spans: [BlockSpan] = [], index = startLine, consulted = startLine, blockStart = startLine
        func raw(_ i: Int) -> String { consulted = max(consulted, i); return lines[i] }
        func trimmed(_ i: Int) -> String { raw(i).trimmingCharacters(in: .whitespacesAndNewlines) }
        // Bounds checks count as reads: a block that stopped at the end of the input may grow.
        func has(_ i: Int) -> Bool { consulted = max(consulted, i); return i < lines.count }
        func emit(_ block: MarkdownBlock) {
            spans.append(BlockSpan(block: block, startLine: blockStart, endLine: index, lastConsultedLine: consulted))
        }
        func bulletBody(_ line: String) -> String? {
            guard let first = line.first, first == "-" || first == "*" || first == "+" || first == "•" else { return nil }
            let rest = line.dropFirst()
            guard let sep = rest.first, sep == " " || sep == "\t" else { return nil }
            return String(rest.dropFirst())
        }
        func numbered(_ line: String) -> (String, String)? {
            guard let sepIdx = line.firstIndex(where: { $0 == "." || $0 == ")" }),
                  !line[..<sepIdx].isEmpty,
                  line[..<sepIdx].allSatisfy(\.isNumber) else { return nil }
            let afterSep = line.index(after: sepIdx)
            guard afterSep < line.endIndex, line[afterSep] == " " || line[afterSep] == "\t" else { return nil }
            return (String(line[..<sepIdx]), String(line[line.index(after: afterSep)...]))
        }
        func isAtxHeading(_ s: String) -> Bool {
            let hashes = s.prefix(while: { $0 == "#" }).count
            return (1...6).contains(hashes) && (s.dropFirst(hashes).hasPrefix(" ") || s.dropFirst(hashes).hasPrefix("\t"))
        }
        func cleanHeadingText(_ rawHeading: String) -> String {
            let trimmedHeading = rawHeading.trimmingCharacters(in: .whitespaces)
            guard trimmedHeading.hasSuffix("#") else { return trimmedHeading }
            let withoutHashes = trimmedHeading.reversed().drop(while: { $0 == "#" })
            if let lastBeforeHashes = withoutHashes.first, lastBeforeHashes == " " || lastBeforeHashes == "\t" {
                return String(withoutHashes.reversed()).trimmingCharacters(in: .whitespaces)
            }
            return trimmedHeading
        }
        func openingFence(_ s: String) -> (char: Character, count: Int, language: String)? {
            guard let first = s.first, first == "`" || first == "~" else { return nil }
            let count = s.prefix(while: { $0 == first }).count
            guard count >= 3 else { return nil }
            let info = String(s.dropFirst(count)).trimmingCharacters(in: .whitespaces)
            // CommonMark: backtick fence info strings cannot contain backticks (keeps line-start ```foo``` inline).
            if first == "`", info.contains("`") { return nil }
            return (first, count, info)
        }
        func isClosingFence(_ s: String, char: Character, minCount: Int) -> Bool {
            let count = s.prefix(while: { $0 == char }).count
            return count >= minCount && s.dropFirst(count).allSatisfy(\.isWhitespace)
        }
        func isStandaloneImageLine(_ s: String) -> Bool {
            guard s.contains("![") else { return false }
            let extracted = MarkdownImageExtractor.extract(from: s)
            return extracted.cleanedText.isEmpty && !extracted.images.isEmpty
        }
        func startsBlock(_ i: Int) -> Bool {
            let s = trimmed(i)
            return s.isEmpty || isAtxHeading(s) || s.hasPrefix(">") || openingFence(s) != nil
                || HCMarkdownDetails.isOpeningLine(s)
                || bulletBody(s) != nil
                || s.hasPrefix("$$") || HCTeXProseGuard.opensBracketMath(s) || isDivider(s) || numbered(s) != nil
                || isStandaloneImageLine(s) || (has(i + 1) && validTableHeaders(headerLine: s, separatorLine: trimmed(i + 1)) != nil)
        }
        func collectListContinuation(initial: String, markerIndent: Int) -> String {
            var parts = [initial]
            while has(index) {
                let nextRaw = raw(index)
                let nextTrimmed = nextRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !nextTrimmed.isEmpty,
                      indentColumns(nextRaw) > markerIndent,
                      !startsBlock(index) else { break }
                parts.append(nextTrimmed)
                index += 1
            }
            return parts.joined(separator: "\n")
        }
        func emitImages(_ images: [MarkdownImageExtractor.Extracted]) {
            for img in images {
                emit(.image(id: firstID + spans.count, alt: img.alt, source: img.source))
            }
        }
        while index < lines.count {
            consulted = index
            blockStart = index
            let line = trimmed(index), id = firstID + spans.count
            if line.isEmpty { index += 1; continue }
            if let fence = openingFence(line) {
                index += 1; var code: [String] = []
                while has(index), !isClosingFence(trimmed(index), char: fence.char, minCount: fence.count) {
                    code.append(raw(index)); index += 1
                }
                if has(index) { index += 1 }
                emit(.codeBlock(id: id, language: fence.language, code: code.joined(separator: "\n"))); continue
            }
            if HCMarkdownDetails.isOpeningLine(line) {
                var collected: [String] = []
                var depth = 0
                var innerFence: (char: Character, count: Int)?
                while has(index) {
                    let currentRaw = raw(index)
                    let currentTrimmed = currentRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                    collected.append(currentRaw)
                    index += 1
                    if let fence = innerFence {
                        if isClosingFence(currentTrimmed, char: fence.char, minCount: fence.count) {
                            innerFence = nil
                        }
                        continue
                    }
                    if let opened = openingFence(currentTrimmed) {
                        innerFence = (opened.char, opened.count)
                        continue
                    }
                    depth += HCMarkdownDetails.depthDelta(in: currentRaw)
                    if depth <= 0 { break }
                }
                let extracted = HCMarkdownDetails.extract(from: collected.joined(separator: "\n"))
                emit(.details(id: id, summary: extracted.summary, body: extracted.body)); continue
            }
            if line.hasPrefix("$$") || HCTeXProseGuard.opensBracketMath(line) {
                let isBracket = line.hasPrefix("\\[")
                let closing = isBracket ? "\\]" : "$$"
                if !isBracket && line.count > 4 && line.hasSuffix("$$") {
                    let source = raw(index); index += 1
                    emit(.math(id: id, source: source)); continue
                }
                if isBracket && line.count > 4 && line.hasSuffix("\\]") {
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
                    let joined = source.joined(separator: "\n")
                    let isEscapedProse: Bool = {
                        guard isBracket else { return false }
                        var inner = joined.trimmingCharacters(in: .whitespacesAndNewlines)
                        if inner.hasPrefix("\\[") { inner.removeFirst(2) }
                        if inner.hasSuffix("\\]") { inner.removeLast(2) }
                        return HCTeXProseGuard.isProse(inner)
                    }()
                    if !isEscapedProse {
                        index = scan
                        emit(.math(id: id, source: joined)); continue
                    }
                }
                // Unclosed `$$` / `\[` mid-stream or escaped prose: render as plain paragraph so trailing lines never flicker.
            }
            if isDivider(line) { index += 1; emit(.divider(id: id)); continue }
            if has(index + 1), let parsedTable = validTableHeaders(headerLine: line, separatorLine: trimmed(index + 1)) {
                let headers = parsedTable.headers
                var rows: [[String]] = []; index += 2
                while has(index), !trimmed(index).isEmpty, trimmed(index).contains("|") {
                    let cells = tableCells(trimmed(index))
                    rows.append(Array((cells + Array(repeating: "", count: headers.count)).prefix(headers.count))); index += 1
                }
                emit(.table(id: id, headers: headers, rows: rows, alignments: parsedTable.alignments)); continue
            }
            if line.hasPrefix(">") {
                var quote: [String] = []
                while has(index), trimmed(index).hasPrefix(">") {
                    let text = String(trimmed(index).dropFirst()); quote.append(text.hasPrefix(" ") ? String(text.dropFirst()) : text); index += 1
                }
                if let firstLine = quote.first, let alert = HCMarkdownAlerts.parseHeader(firstLine) {
                    var bodyLines: [String] = []
                    if !alert.remainder.isEmpty { bodyLines.append(alert.remainder) }
                    bodyLines.append(contentsOf: quote.dropFirst())
                    emit(.alert(id: id, kind: alert.kind, text: bodyLines.joined(separator: "\n")))
                } else {
                    emit(.blockquote(id: id, text: quote.joined(separator: "\n")))
                }
                continue
            }
            let hashes = line.prefix(while: { $0 == "#" }).count
            if (1...6).contains(hashes), line.dropFirst(hashes).hasPrefix(" ") || line.dropFirst(hashes).hasPrefix("\t") {
                index += 1; emit(.heading(id: id, level: hashes, text: cleanHeadingText(String(line.dropFirst(hashes + 1))))); continue
            }
            if let value = bulletBody(line) {
                let markerIndent = indentColumns(raw(index))
                index += 1
                if value.hasPrefix("[ ] ") || value.lowercased().hasPrefix("[x] ") {
                    let body = collectListContinuation(initial: String(value.dropFirst(4)), markerIndent: markerIndent)
                    let extracted = MarkdownImageExtractor.extract(from: body)
                    if !extracted.cleanedText.isEmpty || extracted.images.isEmpty {
                        emit(.task(id: firstID + spans.count, checked: value.lowercased().hasPrefix("[x]"), text: extracted.cleanedText))
                    }
                    emitImages(extracted.images)
                } else {
                    let fullValue = collectListContinuation(initial: value, markerIndent: markerIndent)
                    let extracted = MarkdownImageExtractor.extract(from: fullValue)
                    if !extracted.cleanedText.isEmpty || extracted.images.isEmpty {
                        emit(.bullet(id: firstID + spans.count, text: extracted.cleanedText))
                    }
                    emitImages(extracted.images)
                }
                continue
            }
            if let (number, text) = numbered(line) {
                let markerIndent = indentColumns(raw(index))
                index += 1
                let fullText = collectListContinuation(initial: text, markerIndent: markerIndent)
                let extracted = MarkdownImageExtractor.extract(from: fullText)
                if !extracted.cleanedText.isEmpty || extracted.images.isEmpty {
                    emit(.numbered(id: firstID + spans.count, index: number, text: extracted.cleanedText))
                }
                emitImages(extracted.images)
                continue
            }
            if line.contains("![") {
                let extracted = MarkdownImageExtractor.extract(from: line)
                if extracted.cleanedText.isEmpty, !extracted.images.isEmpty {
                    index += 1
                    emitImages(extracted.images)
                    continue
                }
            }
            var paragraph = [raw(index)]; index += 1
            while has(index), !startsBlock(index) { paragraph.append(raw(index)); index += 1 }
            let joined = paragraph.joined(separator: "\n")
            let extracted = MarkdownImageExtractor.extract(from: joined)
            if extracted.images.isEmpty {
                emit(.paragraph(id: id, text: joined))
            } else {
                if !extracted.cleanedText.isEmpty {
                    emit(.paragraph(id: firstID + spans.count, text: extracted.cleanedText))
                }
                emitImages(extracted.images)
            }
        }
        return spans
    }
}
