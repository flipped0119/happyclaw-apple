import Foundation

// MARK: - Offline Mermaid Structure Preview (Linear Lexer, Zero External CDN Dependency)

public struct HCMermaidEdge: Identifiable, Sendable, Equatable {
    public let id: Int
    public let from: String
    public let label: String?
    public let to: String
}

public enum HCMermaidParser {
    public static let maxParsedEdges = 80
    public static let previewEdgeLimit = 12

    private static let alwaysIgnoredDirectives: Set<String> = [
        "style", "classdef", "linkstyle", "click", "direction",
        "autonumber", "acctitle", "accdescr", "dateformat", "axisformat",
        "activate", "deactivate",
    ]

    private static let keywordDirectives: Set<String> = [
        "end", "else", "note", "loop", "alt", "opt", "par", "and",
        "critical", "option", "break", "rect", "title", "section", "class",
    ]

    private static let fixedArrows = [
        "<-->", "o--o", "x--x",
        "-->>-", "-->>+", "-->>", "->>-", "->>+", "->>",
        "-.->", "-.-",
        "<|..", "..|>", "<|--", "--|>",
        "--->", "<---",
        "*--", "--*", "o--", "--o", "x--", "--x",
        "..>", "<..",
        "==>", "===",
        "-->", "<--", "---", "--)",
        "->", "-)", "-x",
        "--", "..",
    ]

    /// True for `mermaid`, `Mermaid`, or fenced info strings such as `mermaid title="arch"`.
    public static func isMermaidLanguage(_ raw: String) -> Bool {
        let firstToken = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0.isWhitespace })
            .first
        return firstToken?.lowercased() == "mermaid"
    }

    /// Deterministic process-independent key (FNV-1a 64-bit + UTF-8 byte count) for UI state storage.
    public static func stableKey(for source: String, prefix: String) -> String {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in source.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return "\(prefix):\(source.utf8.count):\(String(hash, radix: 16))"
    }

    private struct HeaderInfo {
        let kind: Kind
        let title: String

        enum Kind {
            case flowchart, sequence, state, classDiagram, erDiagram, sourceOnly, generic
        }
    }

    /// Lazily scans only up to the first non-empty, non-comment line (O(first line), no full split).
    private static func firstMeaningfulLine(in source: String) -> String {
        var idx = source.startIndex
        while idx < source.endIndex {
            while idx < source.endIndex && (source[idx] == " " || source[idx] == "\t" || source[idx].isNewline) {
                idx = source.index(after: idx)
            }
            guard idx < source.endIndex else { return "" }
            let start = idx
            while idx < source.endIndex && !source[idx].isNewline {
                idx = source.index(after: idx)
            }
            let line = source[start..<idx].trimmingCharacters(in: .whitespaces)
            if !line.isEmpty && !line.hasPrefix("%%") {
                return line
            }
        }
        return ""
    }

    private static func matchesDiagramKeyword(_ line: String, keyword: String) -> Bool {
        guard line.hasPrefix(keyword) else { return false }
        guard let next = line.index(line.startIndex, offsetBy: keyword.count, limitedBy: line.endIndex) else { return false }
        return next == line.endIndex || line[next].isWhitespace || line[next] == "-"
    }

    private static func headerInfo(for source: String) -> HeaderInfo {
        let first = firstMeaningfulLine(in: source).lowercased()
        if matchesDiagramKeyword(first, keyword: "sequencediagram") { return HeaderInfo(kind: .sequence, title: "时序结构预览 · Sequence") }
        if matchesDiagramKeyword(first, keyword: "statediagram") { return HeaderInfo(kind: .state, title: "状态结构预览 · State") }
        if matchesDiagramKeyword(first, keyword: "classdiagram") { return HeaderInfo(kind: .classDiagram, title: "类结构预览 · Class") }
        if matchesDiagramKeyword(first, keyword: "erdiagram") { return HeaderInfo(kind: .erDiagram, title: "实体关系预览 · ER") }
        if matchesDiagramKeyword(first, keyword: "xychart") { return HeaderInfo(kind: .sourceOnly, title: "数据图表源码 · Chart") }
        if matchesDiagramKeyword(first, keyword: "pie") { return HeaderInfo(kind: .sourceOnly, title: "饼图源码 · Pie") }
        if matchesDiagramKeyword(first, keyword: "gantt") { return HeaderInfo(kind: .sourceOnly, title: "甘特图源码 · Gantt") }
        if matchesDiagramKeyword(first, keyword: "mindmap") { return HeaderInfo(kind: .sourceOnly, title: "思维导图源码 · Mindmap") }
        if matchesDiagramKeyword(first, keyword: "gitgraph") { return HeaderInfo(kind: .sourceOnly, title: "Git 分支源码 · gitGraph") }
        if matchesDiagramKeyword(first, keyword: "flowchart") || matchesDiagramKeyword(first, keyword: "graph") {
            return HeaderInfo(kind: .flowchart, title: "流程结构预览 · Flowchart")
        }
        return HeaderInfo(kind: .generic, title: "Mermaid 结构预览")
    }

    public static func diagramKindTitle(_ source: String) -> String {
        headerInfo(for: source).title
    }

    public static func parseEdges(_ source: String) -> [HCMermaidEdge] {
        parseDiagram(source).edges
    }

    public struct ParseOutput: Equatable, Sendable {
        public let title: String
        public let edges: [HCMermaidEdge]
        public let hasMoreEdges: Bool
    }

    /// Parses Mermaid relations in linear time (no backtracking regexes).
    public static func parseDiagram(_ source: String) -> ParseOutput {
        let header = headerInfo(for: source)
        // Source-only chart kinds never attempt edge extraction (avoids false edges from task titles).
        if header.kind == .sourceOnly {
            return ParseOutput(title: header.title, edges: [], hasMoreEdges: false)
        }
        let isState = header.kind == .state
        let statements = splitStatements(source)

        var labelsByNodeId: [String: String] = [:]
        var edges: [HCMermaidEdge] = []
        var hasMoreEdges = false

        // First pass: explicit aliases (`participant`, `actor`, `state`, `subgraph`) first,
        // then node definitions without overwriting explicit aliases or reading inside quotes/labels/colons.
        for rawStatement in statements {
            let line = stripTrailingComment(rawStatement).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("%%") else { continue }
            if let (id, label) = parseAliasDeclaration(line) {
                if !label.isEmpty { labelsByNodeId[id] = label }
                continue
            }
            if isIgnoredStatement(line) { continue }
            collectNodeLabels(in: line, into: &labelsByNodeId)
        }

        // Second pass: extract edges from each statement.
        for rawStatement in statements {
            let line = stripTrailingComment(rawStatement).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("%%") else { continue }
            if isIgnoredStatement(line) || parseAliasDeclaration(line) != nil { continue }
            if line.lowercased().hasPrefix("subgraph") && isFollowedByWhitespaceOrEnd(line, after: 8) { continue }

            let remaining = maxParsedEdges - edges.count
            let (extracted, truncated) = parseEdges(in: line, labels: labelsByNodeId, isState: isState, limit: remaining)
            for edge in extracted {
                edges.append(HCMermaidEdge(id: edges.count, from: edge.from, label: edge.label, to: edge.to))
            }
            if truncated {
                hasMoreEdges = true
                return ParseOutput(title: header.title, edges: edges, hasMoreEdges: hasMoreEdges)
            }
        }

        return ParseOutput(title: header.title, edges: edges, hasMoreEdges: hasMoreEdges)
    }

    // MARK: - Quote & Statement Helpers

    private static func isEscaped(in text: String, at idx: String.Index) -> Bool {
        var backslashes = 0
        var cursor = idx
        while cursor > text.startIndex {
            cursor = text.index(before: cursor)
            if text[cursor] == "\\" {
                backslashes += 1
            } else {
                break
            }
        }
        return backslashes % 2 == 1
    }

    private static func isFollowedByWhitespaceOrEnd(_ text: String, after offset: Int) -> Bool {
        guard let idx = text.index(text.startIndex, offsetBy: offset, limitedBy: text.endIndex) else { return false }
        return idx == text.endIndex || text[idx].isWhitespace
    }

    private static func splitStatements(_ source: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inQuote = false
        var inComment = false
        var idx = source.startIndex
        while idx < source.endIndex {
            let ch = source[idx]
            if ch.isNewline {
                if inQuote && !inComment {
                    // Keep multi-line quoted labels inside the same statement as a single space.
                    current.append(" ")
                } else {
                    if !current.isEmpty { result.append(current); current = "" }
                    inComment = false
                }
            } else if inComment {
                // Ignore quotes and semicolons inside `%%` comments until end of line.
                current.append(ch)
            } else if ch == "%" && !inQuote {
                let next = source.index(after: idx)
                if next < source.endIndex && source[next] == "%" {
                    inComment = true
                    current.append(ch)
                    current.append(source[next])
                    idx = next
                } else {
                    current.append(ch)
                }
            } else if ch == "\"" && !isEscaped(in: source, at: idx) {
                inQuote.toggle()
                current.append(ch)
            } else if ch == ";" && !inQuote {
                if !current.isEmpty { result.append(current); current = "" }
            } else {
                current.append(ch)
            }
            idx = source.index(after: idx)
        }
        if !current.isEmpty { result.append(current) }
        return result
    }

    private static func stripTrailingComment(_ line: String) -> String {
        var inQuote = false
        var idx = line.startIndex
        var prevPercent = false
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == "\"" && !isEscaped(in: line, at: idx) {
                inQuote.toggle()
                prevPercent = false
            } else if ch == "%" && !inQuote {
                if prevPercent {
                    return String(line[..<line.index(before: idx)])
                }
                prevPercent = true
            } else {
                prevPercent = false
            }
            idx = line.index(after: idx)
        }
        return line
    }

    private static func isIgnoredStatement(_ line: String) -> Bool {
        let parts = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        guard let firstRaw = parts.first else { return true }
        let first = firstRaw.lowercased()
        if alwaysIgnoredDirectives.contains(first) { return true }
        guard keywordDirectives.contains(first) else { return false }
        // Standalone `end` / `else` closes a block; `End --> Cleanup` or `End[结束] --> Cleanup` is an edge.
        guard parts.count == 2 else { return true }
        let restString = String(parts[1])
        var probeIdx = restString.startIndex
        _ = readBracketLabel(in: restString, from: &probeIdx)
        skipHorizontalWhitespace(in: restString, from: &probeIdx)
        return readConnector(in: restString, from: &probeIdx) == nil
    }

    private static func parseAliasDeclaration(_ line: String) -> (id: String, label: String)? {
        let parts = line.split(maxSplits: 1, whereSeparator: { $0.isWhitespace })
        guard parts.count == 2 else { return nil }
        let keyword = parts[0].lowercased()
        let rest = parts[1].trimmingCharacters(in: .whitespaces)

        if keyword == "participant" || keyword == "actor" {
            if let asRange = lastUnquotedAsRange(in: rest) {
                let id = rest[..<asRange.lowerBound].trimmingCharacters(in: .whitespaces)
                let label = unquote(rest[asRange.upperBound...].trimmingCharacters(in: .whitespaces))
                if !id.isEmpty && !label.isEmpty { return (id, label) }
            }
            return nil
        }

        if keyword == "state" {
            if let asRange = lastUnquotedAsRange(in: rest) {
                let label = unquote(rest[..<asRange.lowerBound].trimmingCharacters(in: .whitespaces))
                let id = rest[asRange.upperBound...].trimmingCharacters(in: .whitespaces)
                if !id.isEmpty && !label.isEmpty { return (id, label) }
            }
            return nil
        }

        if keyword == "subgraph" {
            var idx = rest.startIndex
            guard let id = readNodeID(in: rest, from: &idx) else { return nil }
            skipHorizontalWhitespace(in: rest, from: &idx)
            if let label = readBracketLabel(in: rest, from: &idx), !label.isEmpty {
                return (id, label)
            }
        }
        return nil
    }

    /// Finds the last ` as ` separator outside double quotes (handles `state "save as draft" as Draft`).
    private static func lastUnquotedAsRange(in text: String) -> Range<String.Index>? {
        var inQuote = false
        var lastMatch: Range<String.Index>?
        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "\"" && !isEscaped(in: text, at: idx) {
                inQuote.toggle()
            } else if !inQuote, ch.isWhitespace {
                let afterFirstWS = text.index(after: idx)
                if let afterAs = text.index(afterFirstWS, offsetBy: 2, limitedBy: text.endIndex),
                   afterAs < text.endIndex,
                   text[afterFirstWS..<afterAs].lowercased() == "as",
                   text[afterAs].isWhitespace {
                    lastMatch = idx..<text.index(after: afterAs)
                }
            }
            idx = text.index(after: idx)
        }
        return lastMatch
    }

    // MARK: - Node Labels & Token Scanning

    /// Collects node labels strictly from node positions (outside quotes, pipe labels, and trailing `: text`),
    /// without overwriting explicit aliases from `participant`/`actor`/`state`/`subgraph`.
    private static func collectNodeLabels(in line: String, into labels: inout [String: String]) {
        var idx = line.startIndex
        var inQuote = false
        var inPipe = false
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == "\"" && !isEscaped(in: line, at: idx) {
                inQuote.toggle()
                idx = line.index(after: idx)
                continue
            }
            if inQuote {
                idx = line.index(after: idx)
                continue
            }
            if ch == "|" {
                inPipe.toggle()
                idx = line.index(after: idx)
                continue
            }
            if inPipe {
                idx = line.index(after: idx)
                continue
            }
            // Trailing `: message` text never contains node definitions.
            if ch == ":" {
                break
            }
            if ch == " " || ch == "\t" {
                idx = line.index(after: idx)
                continue
            }
            if ch == "[" || ch == "(" || ch == "{" {
                idx = line.index(after: idx)
                continue
            }
            let saved = idx
            // Skip inline arrow labels (`-- "label" -->`) so quoted text inside arrows never triggers node capture.
            if readConnector(in: line, from: &idx) != nil {
                continue
            }
            idx = saved
            if let id = readNodeID(in: line, from: &idx) {
                skipHorizontalWhitespace(in: line, from: &idx)
                if id != "[*]", let label = readBracketLabel(in: line, from: &idx), !label.isEmpty {
                    if labels[id] == nil {
                        labels[id] = label
                    }
                    continue
                }
            }
            if idx == saved {
                idx = line.index(after: idx)
            }
        }
    }

    private struct NodeGroup {
        let ids: [String]
        let inlineLabels: [String: String]
    }

    private static func parseEdges(
        in line: String,
        labels: [String: String],
        isState: Bool,
        limit: Int
    ) -> (edges: [(from: String, label: String?, to: String)], truncated: Bool) {
        let lower = line.lowercased()
        if lower.hasPrefix("flowchart ") || lower.hasPrefix("graph ")
            || lower == "sequencediagram" || lower.hasPrefix("statediagram")
            || lower == "classdiagram" || lower == "erdiagram" {
            return ([], false)
        }

        var idx = line.startIndex
        guard let firstGroup = readNodeGroup(in: line, from: &idx) else { return ([], false) }

        var localLabels = labels
        for (k, v) in firstGroup.inlineLabels where localLabels[k] == nil { localLabels[k] = v }

        var currentGroup = firstGroup
        var results: [(from: String, label: String?, to: String)] = []

        while idx < line.endIndex {
            skipHorizontalWhitespace(in: line, from: &idx)
            guard let connector = readConnector(in: line, from: &idx) else { break }
            skipHorizontalWhitespace(in: line, from: &idx)
            guard let nextGroup = readNodeGroup(in: line, from: &idx) else { break }
            for (k, v) in nextGroup.inlineLabels where localLabels[k] == nil { localLabels[k] = v }

            var trailingLabel: String?
            let afterNode = idx
            skipHorizontalWhitespace(in: line, from: &idx)
            if idx < line.endIndex && line[idx] == ":" {
                let textStart = line.index(after: idx)
                let raw = line[textStart...].trimmingCharacters(in: .whitespaces)
                if !raw.isEmpty { trailingLabel = unquote(raw) }
                idx = line.endIndex
            } else {
                idx = afterNode
            }

            let resolvedLabel = normalizeLabel(connector.label ?? trailingLabel)
            for src in currentGroup.ids {
                for dst in nextGroup.ids {
                    if results.count >= limit {
                        return (results, true)
                    }
                    let fromText = displayName(for: src, labels: localLabels, isStart: true, isState: isState)
                    let toText = displayName(for: dst, labels: localLabels, isStart: false, isState: isState)
                    results.append((from: fromText, label: resolvedLabel, to: toText))
                }
            }
            currentGroup = nextGroup
        }

        return (results, false)
    }

    private static func readNodeGroup(in line: String, from idx: inout String.Index) -> NodeGroup? {
        var ids: [String] = []
        var inlineLabels: [String: String] = [:]

        while idx < line.endIndex {
            skipHorizontalWhitespace(in: line, from: &idx)
            guard let id = readNodeID(in: line, from: &idx) else { break }
            skipHorizontalWhitespace(in: line, from: &idx)
            if id != "[*]", let lbl = readBracketLabel(in: line, from: &idx), !lbl.isEmpty {
                inlineLabels[id] = lbl
            }
            ids.append(id)
            let saved = idx
            skipHorizontalWhitespace(in: line, from: &idx)
            if idx < line.endIndex && line[idx] == "&" {
                idx = line.index(after: idx)
                continue
            }
            idx = saved
            break
        }

        return ids.isEmpty ? nil : NodeGroup(ids: ids, inlineLabels: inlineLabels)
    }

    private static func readNodeID(in line: String, from idx: inout String.Index) -> String? {
        guard idx < line.endIndex else { return nil }
        if line[idx...].hasPrefix("[*]") {
            idx = line.index(idx, offsetBy: 3)
            return "[*]"
        }
        guard isNodeIDChar(line[idx]) else { return nil }
        let start = idx
        idx = line.index(after: idx)
        while idx < line.endIndex {
            let ch = line[idx]
            if isNodeIDChar(ch) {
                idx = line.index(after: idx)
                continue
            }
            if ch == "-" {
                let next = line.index(after: idx)
                if next < line.endIndex, isNodeIDChar(line[next]) {
                    idx = next
                    continue
                }
            }
            break
        }
        let id = String(line[start..<idx])
        return id.isEmpty ? nil : id
    }

    private static func isNodeIDChar(_ ch: Character) -> Bool {
        if ch == "_" { return true }
        return ch.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) }
    }

    /// Reads a Mermaid node shape label at `idx`. Tries multi-character delimiters first, falling back
    /// to single-character delimiters when a bracket starts with parens like `A[(v1) 网关]`.
    private static func readBracketLabel(in line: String, from idx: inout String.Index) -> String? {
        guard idx < line.endIndex else { return nil }
        let openPairs: [(open: String, close: String)] = [
            ("([", "])"), ("[(", ")]"), ("[[", "]]"), ("((", "))"),
            ("{{", "}}"), ("[/", "/]"), ("[\\", "\\]"),
            ("[", "]"), ("(", ")"), ("{", "}"), (">", "]"),
        ]
        for pair in openPairs where line[idx...].hasPrefix(pair.open) {
            if let result = matchBracketPair(in: line, from: &idx, open: pair.open, close: pair.close) {
                return result
            }
        }
        return nil
    }

    private static func matchBracketPair(in line: String, from idx: inout String.Index, open: String, close: String) -> String? {
        let start = line.index(idx, offsetBy: open.count)
        var cursor = start
        var inQuote = false
        var depth = 0
        // For flag shape `>...]`, an interior `>` must not raise bracket depth.
        let tracksOpenChar = (open != ">")
        let openSingle = open.last

        while cursor < line.endIndex {
            let ch = line[cursor]
            if ch == "\"" && !isEscaped(in: line, at: cursor) {
                inQuote.toggle()
                cursor = line.index(after: cursor)
                continue
            }
            if !inQuote {
                if depth == 0, line[cursor...].hasPrefix(close) {
                    let raw = line[start..<cursor].trimmingCharacters(in: .whitespaces)
                    idx = line.index(cursor, offsetBy: close.count)
                    return unquote(raw)
                }
                if ch == "(" || ch == "[" || ch == "{" || (tracksOpenChar && open.count == 1 && ch == openSingle) {
                    depth += 1
                } else if depth > 0 && (ch == ")" || ch == "]" || ch == "}") {
                    depth -= 1
                }
            }
            cursor = line.index(after: cursor)
        }
        return nil
    }

    private struct Connector { let label: String? }

    private static func readConnector(in line: String, from idx: inout String.Index) -> Connector? {
        guard idx < line.endIndex else { return nil }
        let rest = line[idx...]

        let labeledPatterns: [(prefix: String, suffixes: [String])] = [
            ("-- ", [" -->", " --->", " ---"]),
            ("-. ", [" .->", " .-"]),
            ("== ", [" ==>", " ==="]),
        ]
        for pattern in labeledPatterns where rest.hasPrefix(pattern.prefix) {
            let labelStart = rest.index(rest.startIndex, offsetBy: pattern.prefix.count)
            if let match = findEarliestUnquotedSuffix(in: line, from: labelStart, suffixes: pattern.suffixes) {
                let rawLabel = line[labelStart..<match.lowerBound].trimmingCharacters(in: .whitespaces)
                if !rawLabel.isEmpty {
                    idx = match.upperBound
                    return Connector(label: unquote(rawLabel))
                }
            }
        }

        if let erEnd = matchERConnectorEnd(in: rest) {
            idx = erEnd
            return Connector(label: nil)
        }

        guard let arrow = fixedArrows.first(where: { rest.hasPrefix($0) }) else { return nil }
        idx = rest.index(rest.startIndex, offsetBy: arrow.count)
        skipHorizontalWhitespace(in: line, from: &idx)

        var label: String?
        if idx < line.endIndex && line[idx] == "|" {
            let start = line.index(after: idx)
            var cursor = start
            var inQuote = false
            while cursor < line.endIndex {
                let ch = line[cursor]
                if ch == "\"" && !isEscaped(in: line, at: cursor) {
                    inQuote.toggle()
                } else if ch == "|" && !inQuote {
                    label = unquote(line[start..<cursor].trimmingCharacters(in: .whitespaces))
                    idx = line.index(after: cursor)
                    break
                }
                cursor = line.index(after: cursor)
            }
        }
        return Connector(label: label)
    }

    private static func findEarliestUnquotedSuffix(in line: String, from start: String.Index, suffixes: [String]) -> Range<String.Index>? {
        var cursor = start
        var inQuote = false
        while cursor < line.endIndex {
            let ch = line[cursor]
            if ch == "\"" && !isEscaped(in: line, at: cursor) {
                inQuote.toggle()
                cursor = line.index(after: cursor)
                continue
            }
            if !inQuote {
                let tail = line[cursor...]
                for suffix in suffixes where tail.hasPrefix(suffix) {
                    return cursor..<line.index(cursor, offsetBy: suffix.count)
                }
            }
            cursor = line.index(after: cursor)
        }
        return nil
    }

    private static func matchERConnectorEnd(in rest: Substring) -> String.Index? {
        var cursor = rest.startIndex
        func isLeftEnd(_ c: Character) -> Bool { c == "|" || c == "o" || c == "}" }
        func isRightEnd(_ c: Character) -> Bool { c == "|" || c == "o" || c == "{" }
        func isLine(_ c: Character) -> Bool { c == "-" || c == "." }
        var leftCount = 0
        while cursor < rest.endIndex && leftCount < 2 && isLeftEnd(rest[cursor]) {
            cursor = rest.index(after: cursor)
            leftCount += 1
        }
        guard leftCount == 2 else { return nil }
        var lineCount = 0
        while cursor < rest.endIndex && lineCount < 2 && isLine(rest[cursor]) {
            cursor = rest.index(after: cursor)
            lineCount += 1
        }
        guard lineCount == 2 else { return nil }
        var rightCount = 0
        while cursor < rest.endIndex && rightCount < 2 && isRightEnd(rest[cursor]) {
            cursor = rest.index(after: cursor)
            rightCount += 1
        }
        return rightCount == 2 ? cursor : nil
    }

    private static func displayName(for id: String, labels: [String: String], isStart: Bool, isState: Bool) -> String {
        if id == "[*]" { return isStart ? "开始" : (isState ? "结束" : "[*]") }
        return labels[id] ?? id
    }

    private static func normalizeLabel(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func unquote(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2, trimmed.first == "\"", trimmed.last == "\"" else {
            return trimmed
        }
        let inner = trimmed.dropFirst().dropLast()
        var out = ""
        out.reserveCapacity(inner.count)
        var idx = inner.startIndex
        while idx < inner.endIndex {
            let ch = inner[idx]
            if ch == "\\" {
                let next = inner.index(after: idx)
                if next < inner.endIndex && (inner[next] == "\"" || inner[next] == "\\") {
                    out.append(inner[next])
                    idx = inner.index(after: next)
                    continue
                }
            }
            out.append(ch)
            idx = inner.index(after: idx)
        }
        return out
    }

    private static func skipHorizontalWhitespace(in text: String, from idx: inout String.Index) {
        while idx < text.endIndex && (text[idx] == " " || text[idx] == "\t") {
            idx = text.index(after: idx)
        }
    }
}

/// Parsed Mermaid previews by source, shared by every card.
/// A recycled card hits the cache; oversized sources (> 16 KB) skip parsing on the main actor.
@MainActor
public enum HCMermaidParseMemo {
    public struct Parsed: Equatable {
        public let title: String
        public let edges: [HCMermaidEdge]
        public let hasMoreEdges: Bool
        public let isOversized: Bool

        public init(title: String, edges: [HCMermaidEdge], hasMoreEdges: Bool = false, isOversized: Bool = false) {
            self.title = title
            self.edges = edges
            self.hasMoreEdges = hasMoreEdges
            self.isOversized = isOversized
        }
    }

    public final class Box {
        public let parsed: Parsed
        public init(_ parsed: Parsed) { self.parsed = parsed }
    }

    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 200
        cache.totalCostLimit = 4 * 1024 * 1024
        return cache
    }()

    /// Above this size the card shows the source as-is instead of parsing on the main actor
    /// (RFC-0003 P0-5): still a final layout on the first frame, never a later jump.
    public nonisolated static let maxParsedUTF16 = 16_000

    public static func parsed(_ source: String) -> Parsed {
        if let hit = cache.object(forKey: source as NSString) { return hit.parsed }
        let oversized = source.utf16.count > maxParsedUTF16
        let output: HCMermaidParser.ParseOutput
        if oversized {
            output = .init(title: HCMermaidParser.diagramKindTitle(source), edges: [], hasMoreEdges: false)
        } else {
            output = HCMermaidParser.parseDiagram(source)
        }
        let parsed = Parsed(
            title: output.title,
            edges: output.edges,
            hasMoreEdges: output.hasMoreEdges,
            isOversized: oversized
        )
        cache.setObject(Box(parsed), forKey: source as NSString, cost: max(64, source.utf8.count))
        return parsed
    }

    public static func isCached(_ source: String) -> Bool { cache.object(forKey: source as NSString) != nil }

    public static func removeAll() { cache.removeAllObjects() }
}
