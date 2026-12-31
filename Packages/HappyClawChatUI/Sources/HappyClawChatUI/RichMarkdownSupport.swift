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
public enum HCSyntaxHighlighter {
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

    public static func canonicalLanguage(_ raw: String) -> String? {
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

    public enum TokenKind: Sendable, Equatable {
        case keyword
        case string
        case comment
        case number
        case type
    }

    public struct TokenSpan: Sendable, Equatable {
        public let range: NSRange
        public let kind: TokenKind
    }

    /// Pure Sendable tokenizer safe to run on background threads (`Task.detached`).
    public nonisolated static func tokenize(_ code: String, language: String) -> [TokenSpan] {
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

    public static func render(code: String, spans: [TokenSpan], isDark: Bool) -> AttributedString {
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

    public static func highlight(_ code: String, language: String, isDark: Bool) -> AttributedString {
        let spans = tokenize(code, language: language)
        return render(code: code, spans: spans, isDark: isDark)
    }
}

// MARK: - Offline LaTeX Math Renderer (Conduit & KaTeX Parity)

public struct HCLaTeXBlockView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.chatRowUIState) private var rowUI
    @Environment(\.chatRowStateScope) private var rowScope
    public let latex: String
    @State private var localShowRaw = false

    private var showRawBinding: Binding<Bool> {
        ChatRowUIStateStore.binding(rowUI, scope: rowScope, part: HCMermaidParser.stableKey(for: latex, prefix: "latex"), fallback: $localShowRaw)
    }

    public var body: some View {
        let radius = max(10, palette.cardCornerRadius - 2)
        let canFormat = HCLaTeXMathFormatter.canFormat(latex)
        let showRaw = showRawBinding.wrappedValue
        let metrics = HCFormulaMetrics.resolve(
            basePointSize: HCMarkdownProseStyle.Level.body.basePointSize,
            dynamicTypeSize: dynamicTypeSize,
            textSize: palette.textSize,
            isBlock: true
        )
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "function")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.accent)
                Text(canFormat ? "公式" : "LaTeX 源码")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.textMuted)
                    .lineLimit(1)
                Spacer()
                if canFormat {
                    Button {
                        HCHaptics.selection()
                        showRawBinding.wrappedValue.toggle()
                    } label: {
                        Text(showRaw ? "渲染视图" : "LaTeX 源码")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(palette.accent)
                            .fixedSize()
                            .padding(.horizontal, 6)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

            if showRaw || !canFormat {
                Text(latex)
                    .font(palette.codeFont)
                    .tracking(0)
                    .foregroundStyle(palette.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal) {
                    Text(HCLaTeXMathFormatter.format(latex))
                        .font(.system(size: metrics.pointSize, weight: .medium, design: .serif)) // hc-allow-fixed-font: dynamically scaled by DynamicTypeSize and palette.textSize
                        .baselineOffset(metrics.baselineOffset)
                        .tracking(0)
                        .foregroundStyle(palette.textPrimary)
                        .frame(minHeight: metrics.minLineHeight, alignment: .leading)
                        .padding(.vertical, 4)
                }
                .scrollIndicators(.hidden)
                .hcExcludedFromSwipeToQuote()
                .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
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

// MARK: - Lazy Conversation Markdown Export (Hermex Parity, Zero Body Disk I/O)

public struct HCConversationMarkdownExport: Transferable, Sendable {
    public let title: String
    public let workspaceName: String
    public let messages: [ChatMessage]

    public init(title: String, workspaceName: String, messages: [ChatMessage]) {
        self.title = title
        self.workspaceName = workspaceName
        self.messages = messages
    }

    public func renderMarkdown() -> String {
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

    /// Always non-empty, sanitized `.txt` filename for `Transferable` export.
    public var exportFilename: String {
        HCTransferableFilename.sanitizeBase(title, fallback: "HappyClaw-Chat", extension: "txt")
    }

    public static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { item in
            Data(item.renderMarkdown().utf8)
        }
        .suggestedFileName { $0.exportFilename }
    }
}
