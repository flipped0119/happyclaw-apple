import Foundation
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
import HappyClawSession

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

// MARK: - Native Offline Multi-Language Syntax Highlighter (Conduit & SwiftUIChat Parity)

/// Fast, zero-dependency offline syntax highlighter with precompiled static regexes
/// and string-literal comment protection for Swift, TypeScript/JavaScript, Python,
/// Shell/Bash, JSON, YAML, Go, Rust, and SQL. Unknown languages render unstyled.
enum HCSyntaxHighlighter {
    private static let keywordSets: [String: [String]] = [
        "swift": ["import", "struct", "class", "enum", "protocol", "extension", "func", "let", "var", "if", "else", "guard", "switch", "case", "default", "for", "while", "in", "return", "async", "await", "throws", "try", "catch", "public", "private", "internal", "fileprivate", "static", "final", "nonisolated", "some", "any", "true", "false", "nil", "self", "Self", "init", "defer", "weak"],
        "typescript": ["import", "export", "from", "const", "let", "var", "function", "async", "await", "return", "if", "else", "switch", "case", "for", "while", "try", "catch", "finally", "throw", "new", "class", "interface", "type", "enum", "extends", "implements", "public", "private", "readonly", "true", "false", "null", "undefined"],
        "python": ["import", "from", "as", "def", "class", "async", "await", "return", "yield", "if", "elif", "else", "for", "while", "in", "try", "except", "finally", "raise", "with", "lambda", "pass", "break", "continue", "True", "False", "None", "and", "or", "not", "is"],
        "bash": ["if", "then", "else", "elif", "fi", "for", "do", "done", "while", "case", "esac", "in", "function", "local", "export", "set", "exit", "return", "echo", "cd", "grep", "awk", "sed", "true", "false"],
        "rust": ["use", "mod", "pub", "fn", "let", "mut", "struct", "enum", "trait", "impl", "for", "in", "while", "loop", "if", "else", "match", "return", "async", "await", "where", "const", "static", "true", "false", "Some", "None", "Ok", "Err"],
        "go": ["package", "import", "func", "type", "struct", "interface", "var", "const", "if", "else", "for", "range", "switch", "case", "default", "return", "go", "defer", "select", "chan", "map", "true", "false", "nil"],
        "sql": ["SELECT", "FROM", "WHERE", "JOIN", "LEFT", "RIGHT", "INNER", "ON", "GROUP", "BY", "ORDER", "LIMIT", "INSERT", "INTO", "VALUES", "UPDATE", "SET", "DELETE", "CREATE", "TABLE", "INDEX", "AND", "OR", "NOT", "NULL", "AS", "DISTINCT", "COUNT"],
    ]

    // Precompiled static regexes — zero compilation inside SwiftUI `body`.
    private static let typeRegex = try? NSRegularExpression(pattern: "\\b[A-Z][A-Za-z0-9_]{2,}\\b", options: [.anchorsMatchLines])
    private static let numberRegex = try? NSRegularExpression(pattern: "\\b(?:0x[0-9A-Fa-f]+|\\d+(?:\\.\\d+)?)\\b", options: [.anchorsMatchLines])
    private static let jsonKeyRegex = try? NSRegularExpression(pattern: "\"[^\"\\n]+\"(?=\\s*:)", options: [.anchorsMatchLines])
    private static let yamlKeyRegex = try? NSRegularExpression(pattern: "^\\s*[A-Za-z0-9_.-]+(?=\\s*:)", options: [.anchorsMatchLines])
    private static let doubleStringRegex = try? NSRegularExpression(pattern: "\"(?:\\\\.|[^\"\\\\\\n])*+\"", options: [.anchorsMatchLines])
    private static let singleStringRegex = try? NSRegularExpression(pattern: "'(?:\\\\.|[^'\\\\\\n])*+'", options: [.anchorsMatchLines])
    private static let rustCharLiteralRegex = try? NSRegularExpression(pattern: "'(?:\\\\(?:u\\{[0-9A-Fa-f]+\\}|x[0-9A-Fa-f]{2}|.)|[^'\\\\\\n])'", options: [.anchorsMatchLines])
    private static let blockCommentRegex = try? NSRegularExpression(pattern: "/\\*[\\s\\S]*?\\*/")
    private static let hashMarkerRegex = try? NSRegularExpression(pattern: "#")
    private static let sqlMarkerRegex = try? NSRegularExpression(pattern: "--")
    private static let slashMarkerRegex = try? NSRegularExpression(pattern: "//")

    private static let keywordRegexByLanguage: [String: NSRegularExpression] = {
        var map: [String: NSRegularExpression] = [:]
        for (lang, words) in keywordSets where !words.isEmpty {
            let joined = words.joined(separator: "|")
            let opts: NSRegularExpression.Options = lang == "sql"
                ? [.anchorsMatchLines, .caseInsensitive]
                : [.anchorsMatchLines]
            if let regex = try? NSRegularExpression(pattern: "\\b(?:\(joined))\\b", options: opts) {
                map[lang] = regex
            }
        }
        return map
    }()

    static func canonicalLanguage(_ raw: String) -> String? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ts", "tsx", "typescript", "js", "jsx", "javascript": return "typescript"
        case "py", "python", "python3": return "python"
        case "sh", "zsh", "bash", "shell": return "bash"
        case "rs", "rust": return "rust"
        case "golang", "go": return "go"
        case "sql", "sqlite", "postgres", "postgresql": return "sql"
        case "json", "jsonc": return "json"
        case "yaml", "yml": return "yaml"
        case "swift": return "swift"
        default: return nil
        }
    }

    enum TokenKind: Sendable, Equatable {
        case keyword
        case string
        case comment
        case number
        case type
    }

    struct TokenSpan: Sendable, Equatable {
        let range: NSRange
        let kind: TokenKind
    }

    /// Pure Sendable tokenizer safe to run on background threads (`Task.detached`).
    nonisolated static func tokenize(_ code: String, language: String) -> [TokenSpan] {
        guard let lang = canonicalLanguage(language), code.utf8.count <= 16_384 else {
            return []
        }

        let nsText = code as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        var spans: [TokenSpan] = []

        func collect(regex: NSRegularExpression?, kind: TokenKind) {
            guard let regex else { return }
            for match in regex.matches(in: code, range: fullRange) {
                spans.append(TokenSpan(range: match.range, kind: kind))
            }
        }

        // 1. Types / UpperCamelCase identifiers
        if lang != "json" && lang != "yaml" && lang != "bash" {
            collect(regex: typeRegex, kind: .type)
        }
        // 2. Numbers
        collect(regex: numberRegex, kind: .number)
        // 3. Language keywords (YAML keys here; JSON keys are applied after strings so string tokens never overwrite them)
        if lang == "yaml" {
            collect(regex: yamlKeyRegex, kind: .type)
        } else if lang != "json" {
            collect(regex: keywordRegexByLanguage[lang], kind: .keyword)
        }
        // 4. Strings (double & single quoted) — capture spans so comments never match inside URLs like "https://..."
        var stringRanges: [NSRange] = []
        if let doubleStringRegex {
            for m in doubleStringRegex.matches(in: code, range: fullRange) {
                stringRanges.append(m.range)
                spans.append(TokenSpan(range: m.range, kind: .string))
            }
        }
        if lang == "rust", let rustCharLiteralRegex {
            // Rust lifetimes (`'a`, `'static`) are not strings; only match single-char literals.
            for m in rustCharLiteralRegex.matches(in: code, range: fullRange) {
                stringRanges.append(m.range)
                spans.append(TokenSpan(range: m.range, kind: .string))
            }
        } else if lang != "json", lang != "rust", let singleStringRegex {
            for m in singleStringRegex.matches(in: code, range: fullRange) {
                stringRanges.append(m.range)
                spans.append(TokenSpan(range: m.range, kind: .string))
            }
        }
        if lang == "json" {
            collect(regex: jsonKeyRegex, kind: .type)
        }
        // 5. Comments (highest precedence): block comments `/* ... */` + line comments outside strings
        if lang != "python" && lang != "bash" && lang != "yaml" && lang != "json", let blockCommentRegex {
            for m in blockCommentRegex.matches(in: code, range: fullRange) {
                let loc = m.range.location
                if stringRanges.contains(where: { loc >= $0.location && loc < ($0.location + $0.length) }) {
                    continue
                }
                spans.append(TokenSpan(range: m.range, kind: .comment))
            }
        }
        let markerRegex: NSRegularExpression?
        if lang == "python" || lang == "bash" || lang == "yaml" {
            markerRegex = hashMarkerRegex
        } else if lang == "sql" {
            markerRegex = sqlMarkerRegex
        } else {
            markerRegex = slashMarkerRegex
        }
        if let markerRegex {
            var lineStart = 0
            while lineStart < nsText.length {
                let lineRange = nsText.lineRange(for: NSRange(location: lineStart, length: 0))
                let contentLen = lineRange.length
                let markers = markerRegex.matches(in: code, range: NSRange(location: lineRange.location, length: contentLen))
                for m in markers {
                    let loc = m.range.location
                    if stringRanges.contains(where: { loc >= $0.location && loc < ($0.location + $0.length) }) {
                        continue
                    }
                    let commentNS = NSRange(location: loc, length: (lineRange.location + contentLen) - loc)
                    spans.append(TokenSpan(range: commentNS, kind: .comment))
                    break
                }
                lineStart = lineRange.location + lineRange.length
            }
        }

        return spans
    }

    static func render(code: String, spans: [TokenSpan], isDark: Bool) -> AttributedString {
        var attributed = AttributedString(code)
        guard !spans.isEmpty else { return attributed }

        let keywordColor = isDark ? Color(red: 0.80, green: 0.56, blue: 0.98) : Color(red: 0.58, green: 0.16, blue: 0.68)
        let stringColor = isDark ? Color(red: 0.55, green: 0.85, blue: 0.62) : Color(red: 0.10, green: 0.50, blue: 0.28)
        let commentColor = isDark ? Color(red: 0.52, green: 0.58, blue: 0.65) : Color(red: 0.45, green: 0.50, blue: 0.56)
        let numberColor = isDark ? Color(red: 0.96, green: 0.72, blue: 0.44) : Color(red: 0.74, green: 0.36, blue: 0.06)
        let typeColor = isDark ? Color(red: 0.45, green: 0.78, blue: 0.98) : Color(red: 0.08, green: 0.42, blue: 0.72)

        for span in spans {
            guard let swiftRange = Range(span.range, in: code),
                  let attrRange = Range(swiftRange, in: attributed) else { continue }
            switch span.kind {
            case .keyword: attributed[attrRange].foregroundColor = keywordColor
            case .string: attributed[attrRange].foregroundColor = stringColor
            case .comment: attributed[attrRange].foregroundColor = commentColor
            case .number: attributed[attrRange].foregroundColor = numberColor
            case .type: attributed[attrRange].foregroundColor = typeColor
            }
        }
        return attributed
    }

    static func highlight(_ code: String, language: String, isDark: Bool) -> AttributedString {
        let spans = tokenize(code, language: language)
        return render(code: code, spans: spans, isDark: isDark)
    }
}

// MARK: - Offline LaTeX Math Renderer (Conduit & KaTeX Parity)

struct HCLaTeXBlockView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.chatRowUIState) private var rowUI
    @Environment(\.chatRowStateScope) private var rowScope
    let latex: String
    @State private var localShowRaw = false

    private var showRawBinding: Binding<Bool> {
        ChatRowUIStateStore.binding(rowUI, scope: rowScope, part: "latex:" + String(latex.hashValue), fallback: $localShowRaw)
    }

    var body: some View {
        let radius = max(10, palette.cardCornerRadius - 2)
        let canFormat = HCLaTeXMathFormatter.canFormat(latex)
        let showRaw = showRawBinding.wrappedValue
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "function")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.accent)
                Text(canFormat ? "公式" : "LaTeX 源码")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.textMuted)
                Spacer()
                if canFormat {
                    Button {
                        HCHaptics.selection()
                        showRawBinding.wrappedValue.toggle()
                    } label: {
                        Text(showRaw ? "渲染视图" : "LaTeX 源码")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(palette.accent)
                    }
                    .buttonStyle(.plain)
                }
            }

            if showRaw || !canFormat {
                Text(latex)
                    .font(palette.codeFont)
                    .foregroundStyle(palette.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(HCLaTeXMathFormatter.format(latex))
                        .hcFont(.body, weight: .medium, design: .serif)
                        .foregroundStyle(palette.textPrimary)
                        .padding(.vertical, 4)
                }
                .hcExcludedFromSwipeToQuote()
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(palette.surface)
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(palette.border.opacity(palette.borderOpacity), lineWidth: 0.7)
                )
        )
    }
}

// MARK: - Offline Mermaid Structure Preview (Edge-List Parser, Zero External CDN Dependency)

struct HCMermaidEdge: Identifiable, Sendable, Equatable {
    let id: Int
    let from: String
    let label: String?
    let to: String
}

enum HCMermaidParser {
    // Disjoint alternatives + possessive quantifiers eliminate exponential backtracking on unclosed quotes/brackets;
    // node IDs allow interior hyphens (`api-gateway`) without swallowing the `-` of compact arrows (`A-->B`).
    private static let nodeRegex = try? NSRegularExpression(
        pattern: #"([A-Za-z0-9_](?:[A-Za-z0-9_\-]*[A-Za-z0-9_])?)\s*[\[\(\{]+(?:"([^"\n]*)"|([^"\]\)\}\n]+))[\]\)\}]+"#
    )
    private static let arrowRegex = try? NSRegularExpression(
        pattern: #"([A-Za-z0-9_\u4e00-\u9fff](?:[A-Za-z0-9_\-\u4e00-\u9fff]*[A-Za-z0-9_\u4e00-\u9fff])?)(?:\s*[\[\(\{](?:"[^"\n]*"|[^"\]\)\}\n])*+[\]\)\}])?\s*(?:--\s+([^-\n]+?)\s+-->|-->|->|==>|-\.->|->>|-->>)\s*(?:\|([^|]+)\|)?\s*([A-Za-z0-9_\u4e00-\u9fff](?:[A-Za-z0-9_\-\u4e00-\u9fff]*[A-Za-z0-9_\u4e00-\u9fff])?)(?:\s*[\[\(\{](?:"[^"\n]*"|[^"\]\)\}\n])*+[\]\)\}])?(?:\s*:\s*(.+))?"#
    )

    static func diagramKindTitle(_ source: String) -> String {
        let first = source
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first(where: { !$0.isEmpty && !$0.hasPrefix("%%") })?
            .lowercased() ?? ""
        if first.hasPrefix("sequencediagram") { return "时序结构预览 · Sequence" }
        if first.hasPrefix("statediagram") { return "状态结构预览 · State" }
        if first.hasPrefix("classdiagram") { return "类结构预览 · Class" }
        if first.hasPrefix("erdiagram") { return "实体关系预览 · ER" }
        if first.hasPrefix("xychart") { return "数据图表源码 · Chart" }
        if first.hasPrefix("flowchart") || first.hasPrefix("graph") { return "流程结构预览 · Flowchart" }
        return "Mermaid 结构预览"
    }

    static func parseEdges(_ source: String) -> [HCMermaidEdge] {
        var labelsByNodeId: [String: String] = [:]
        if let nodeRegex {
            for line in source.components(separatedBy: .newlines) {
                let ns = line as NSString
                for m in nodeRegex.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
                    let id = ns.substring(with: m.range(at: 1))
                    let rawLbl: String
                    if m.range(at: 2).location != NSNotFound {
                        rawLbl = ns.substring(with: m.range(at: 2))
                    } else if m.range(at: 3).location != NSNotFound {
                        rawLbl = ns.substring(with: m.range(at: 3))
                    } else {
                        rawLbl = ""
                    }
                    let lbl = rawLbl.trimmingCharacters(in: .whitespaces)
                    if !lbl.isEmpty { labelsByNodeId[id] = lbl }
                }
            }
        }

        guard let arrowRegex else { return [] }
        var edges: [HCMermaidEdge] = []
        for line in source.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("%%") { continue }
            let ns = trimmed as NSString
            guard let match = arrowRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)) else {
                continue
            }
            let rawFrom = ns.substring(with: match.range(at: 1))
            let rawTo = ns.substring(with: match.range(at: 4))
            var label: String?
            if match.range(at: 2).location != NSNotFound {
                label = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
            } else if match.range(at: 3).location != NSNotFound {
                label = ns.substring(with: match.range(at: 3)).trimmingCharacters(in: .whitespaces)
            } else if match.range(at: 5).location != NSNotFound {
                label = ns.substring(with: match.range(at: 5)).trimmingCharacters(in: .whitespaces)
            }
            edges.append(
                HCMermaidEdge(
                    id: edges.count,
                    from: labelsByNodeId[rawFrom] ?? rawFrom,
                    label: label?.isEmpty == true ? nil : label,
                    to: labelsByNodeId[rawTo] ?? rawTo
                )
            )
            if edges.count >= 24 { break }
        }
        return edges
    }
}

/// Parsed Mermaid previews by source, shared by every card. Parsing is a bounded pair of regex
/// passes (at most 24 edges), so a card parses synchronously on a miss and has its final layout
/// on its first frame; a recycled card hits the cache.
@MainActor
enum HCMermaidParseMemo {
    struct Parsed: Equatable {
        let title: String
        let edges: [HCMermaidEdge]
    }

    final class Box {
        let parsed: Parsed
        init(_ parsed: Parsed) { self.parsed = parsed }
    }

    private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 200
        return cache
    }()

    /// Above this size the card shows the source as-is instead of parsing on the main actor
    /// (RFC-0003 P0-5): still a final layout on the first frame, never a later jump.
    nonisolated static let maxParsedUTF16 = 16_000

    static func parsed(_ source: String) -> Parsed {
        if let hit = cache.object(forKey: source as NSString) { return hit.parsed }
        let edges = source.utf16.count > maxParsedUTF16 ? [] : HCMermaidParser.parseEdges(source)
        let parsed = Parsed(title: HCMermaidParser.diagramKindTitle(source), edges: edges)
        cache.setObject(Box(parsed), forKey: source as NSString)
        return parsed
    }

    static func isCached(_ source: String) -> Bool { cache.object(forKey: source as NSString) != nil }

    static func removeAll() { cache.removeAllObjects() }
}

struct HCMermaidDiagramCard: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.chatRowUIState) private var rowUI
    @Environment(\.chatRowStateScope) private var rowScope
    let source: String
    @State private var localShowSource = false
    @State private var copied = false

    /// Source/preview toggle survives LazyVStack recycling: it lives in the list-scope store.
    private var showSourceBinding: Binding<Bool> {
        ChatRowUIStateStore.binding(rowUI, scope: rowScope, part: "mermaid:" + String(source.hashValue), fallback: $localShowSource)
    }

    var body: some View {
        let radius = max(10, palette.cardCornerRadius - 2)
        let parsed = HCMermaidParseMemo.parsed(source)
        let cachedTitle = parsed.title
        let cachedEdges = parsed.edges
        let showSource = showSourceBinding.wrappedValue

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "point.3.connected.trianglepath.dotted")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.accent)
                Text(cachedTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                Spacer()
                Button {
                    HCHaptics.selection()
                    showSourceBinding.wrappedValue.toggle()
                } label: {
                    Text(showSource ? "结构预览" : "源码")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(palette.accent)
                }
                .buttonStyle(.plain)

                Button {
                    #if os(iOS)
                    UIPasteboard.general.string = source
                    #elseif os(macOS)
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(source, forType: .string)
                    #endif
                    HCHaptics.success()
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.4))
                        copied = false
                    }
                } label: {
                    Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(copied ? palette.success : palette.textSecondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(palette.surface)

            Divider().overlay(palette.border.opacity(0.6))

            if showSource || cachedEdges.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(source)
                        .font(palette.codeFont)
                        .foregroundStyle(palette.textSecondary)
                        .padding(12)
                }
                .hcExcludedFromSwipeToQuote()
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(cachedEdges) { edge in
                        HStack(spacing: 8) {
                            Text(edge.from)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(palette.surface)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .strokeBorder(palette.border.opacity(0.75), lineWidth: 0.7)
                                        )
                                )

                            VStack(spacing: 1) {
                                if let lbl = edge.label {
                                    Text(lbl)
                                        .hcFont(.micro, weight: .medium)
                                        .foregroundStyle(palette.accent)
                                        .lineLimit(1)
                                }
                                Image(systemName: "arrow.right")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(palette.accent)
                            }

                            Text(edge.to)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(palette.accentSoft)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .strokeBorder(palette.accent.opacity(0.28), lineWidth: 0.7)
                                        )
                                )
                            Spacer(minLength: 0)
                        }
                    }
                }
                .padding(12)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(palette.codeBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(palette.border.opacity(palette.borderOpacity), lineWidth: 0.7)
                )
        )
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

// MARK: - Lazy Conversation Markdown Export (Hermex Parity, Zero Body Disk I/O)

struct HCConversationMarkdownExport: Transferable, Sendable {
    let title: String
    let workspaceName: String
    let messages: [ChatMessage]

    func renderMarkdown() -> String {
        var lines: [String] = [
            "# \(title)",
            "",
            "- 工作区：\(workspaceName)",
            "- 消息数：\(messages.count)",
            "",
            "---",
            "",
        ]
        for msg in messages {
            let role = msg.isFromMe ? (msg.senderName.isEmpty ? "HappyClaw" : msg.senderName) : "我"
            let ts = LocalDateTimeFormatter.string(from: msg.timestamp)
            lines.append("### \(role) · \(ts)")
            lines.append("")
            lines.append(msg.content)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { item in
            Data(item.renderMarkdown().utf8)
        }
        .suggestedFileName { item in
            let safe = item.title
                .replacingOccurrences(of: "/", with: "-")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return "\(safe.isEmpty ? "HappyClaw-Chat" : safe).txt"
        }
    }
}
