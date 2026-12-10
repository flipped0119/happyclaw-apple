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
        // 3. Language keywords (or JSON/YAML keys)
        if lang == "json" {
            collect(regex: jsonKeyRegex, kind: .type)
        } else if lang == "yaml" {
            collect(regex: yamlKeyRegex, kind: .type)
        } else {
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
        if lang != "json", let singleStringRegex {
            for m in singleStringRegex.matches(in: code, range: fullRange) {
                stringRanges.append(m.range)
                spans.append(TokenSpan(range: m.range, kind: .string))
            }
        }
        // 5. Comments (highest precedence): first comment delimiter per line outside string literals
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

/// Converts common LaTeX math syntax (`\frac`, `\sqrt`, Greek letters, operators, superscripts/subscripts)
/// into clean Unicode math typography using single-pass command tokenization so short command names
/// (`\le`, `\cdot`, `\to`) never corrupt longer commands (`\left`, `\leftarrow`, `\cdots`, `\top`).
enum HCLaTeXMathFormatter {
    private static let commandTable: [String: String] = [
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ",
        "epsilon": "ε", "varepsilon": "ε", "theta": "θ", "lambda": "λ", "mu": "μ",
        "pi": "π", "sigma": "σ", "tau": "τ", "phi": "φ", "varphi": "φ", "omega": "ω",
        "Delta": "Δ", "Sigma": "Σ", "Omega": "Ω", "Pi": "Π", "Lambda": "Λ",
        "infty": "∞", "sum": "∑", "prod": "∏", "int": "∫", "partial": "∂",
        "nabla": "∇", "times": "×", "cdot": "·", "div": "÷", "pm": "±", "mp": "∓",
        "leq": "≤", "le": "≤", "geq": "≥", "ge": "≥", "neq": "≠", "ne": "≠",
        "approx": "≈", "equiv": "≡", "in": "∈", "notin": "∉", "subset": "⊂", "subseteq": "⊆",
        "cup": "∪", "cap": "∩", "forall": "∀", "exists": "∃", "top": "⊤", "bot": "⊥",
        "rightarrow": "→", "to": "→", "leftarrow": "←", "Rightarrow": "⇒", "Leftarrow": "⇐", "Leftrightarrow": "⇔",
        "ldots": "…", "cdots": "⋯", "dots": "…", "sqrt": "√",
        "left": "", "right": "", "big": "", "Big": "", "bigl": "", "bigr": "",
    ]

    private static let superscripts: [Character: Character] = [
        "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴", "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
        "+": "⁺", "-": "⁻", "=": "⁼", "(": "⁽", ")": "⁾", "n": "ⁿ", "i": "ⁱ", "x": "ˣ", "y": "ʸ",
    ]

    private static let subscripts: [Character: Character] = [
        "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄", "5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉",
        "+": "₊", "-": "₋", "=": "₌", "(": "₍", ")": "₎", "i": "ᵢ", "j": "ⱼ", "n": "ₙ", "k": "ₖ", "x": "ₓ",
    ]

    private static let fracRegex = try? NSRegularExpression(pattern: #"\\frac\{([^{}]+)\}\{([^{}]+)\}"#)
    private static let sqrtRegex = try? NSRegularExpression(pattern: #"\\sqrt\{([^{}]+)\}"#)
    private static let textRegex = try? NSRegularExpression(pattern: #"\\(?:text|mathrm|mathbf|mathit)\{([^{}]+)\}"#)
    private static let commandRegex = try? NSRegularExpression(pattern: #"\\([A-Za-z]+)"#)
    private static let superscriptRegex = try? NSRegularExpression(pattern: #"\^(?:\{([^{}]+)\}|([A-Za-z0-9+-]))"#)
    private static let subscriptRegex = try? NSRegularExpression(pattern: #"_(?:\{([^{}]+)\}|([A-Za-z0-9+-]))"#)

    /// Formatted results by source (RFC-0003 P0-5): `format` runs a dozen regex passes and was
    /// re-run on the main actor every time a formula block re-rendered or scrolled back in.
    nonisolated(unsafe) private static let formatted: NSCache<NSString, NSString> = {
        let cache = NSCache<NSString, NSString>()
        cache.countLimit = 256
        return cache
    }()

    static func format(_ latex: String) -> String {
        let key = latex as NSString
        if let hit = formatted.object(forKey: key) { return hit as String }
        let result = render(latex)
        formatted.setObject(result as NSString, forKey: key)
        return result
    }

    private static func render(_ latex: String) -> String {
        var s = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("$$") && s.hasSuffix("$$") && s.count >= 4 {
            s = String(s.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        // 1. Structural macros first (\frac{a}{b}, \sqrt{x}, \text{...})
        if let fracRegex {
            for _ in 0 ..< 4 {
                let range = NSRange(s.startIndex..., in: s)
                let next = fracRegex.stringByReplacingMatches(in: s, range: range, withTemplate: "($1) / ($2)")
                if next == s { break }
                s = next
            }
        }
        if let sqrtRegex {
            for _ in 0 ..< 4 {
                let range = NSRange(s.startIndex..., in: s)
                let next = sqrtRegex.stringByReplacingMatches(in: s, range: range, withTemplate: "√($1)")
                if next == s { break }
                s = next
            }
        }
        if let textRegex {
            let range = NSRange(s.startIndex..., in: s)
            s = textRegex.stringByReplacingMatches(in: s, range: range, withTemplate: "$1")
        }
        // 2. Single-pass full-command tokenization (\([A-Za-z]+)) — eliminates all short-prefix collisions
        if let commandRegex {
            let matches = commandRegex.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed()
            for match in matches {
                guard let fullRange = Range(match.range, in: s),
                      let cmdRange = Range(match.range(at: 1), in: s) else { continue }
                let cmd = String(s[cmdRange])
                if let replacement = commandTable[cmd] {
                    s.replaceSubrange(fullRange, with: replacement)
                }
            }
        }
        // 3. Superscripts and subscripts
        s = replaceScript(in: s, regex: superscriptRegex, table: superscripts)
        s = replaceScript(in: s, regex: subscriptRegex, table: subscripts)
        // 4. Clean spacing escapes
        s = s.replacingOccurrences(of: "\\,", with: " ")
            .replacingOccurrences(of: "\\;", with: " ")
            .replacingOccurrences(of: "\\ ", with: " ")
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func replaceScript(in input: String, regex: NSRegularExpression?, table: [Character: Character]) -> String {
        guard let regex else { return input }
        var result = input
        let matches = regex.matches(in: result, range: NSRange(result.startIndex..., in: result)).reversed()
        for match in matches {
            let payloadRange = match.range(at: 1).location != NSNotFound ? match.range(at: 1) : match.range(at: 2)
            guard let fullSwift = Range(match.range, in: result),
                  let payloadSwift = Range(payloadRange, in: result) else { continue }
            let payload = String(result[payloadSwift])
            let converted = String(payload.compactMap { table[$0] })
            if converted.count == payload.count {
                result.replaceSubrange(fullSwift, with: converted)
            }
        }
        return result
    }
}

struct HCLaTeXBlockView: View {
    @Environment(\.hcPalette) private var palette
    let latex: String
    @State private var showRaw = false

    var body: some View {
        let radius = max(10, palette.cardCornerRadius - 2)
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "function")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.accent)
                Text("公式")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.textMuted)
                Spacer()
                Button {
                    HCHaptics.selection()
                    showRaw.toggle()
                } label: {
                    Text(showRaw ? "渲染视图" : "LaTeX 源码")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(palette.accent)
                }
                .buttonStyle(.plain)
            }

            if showRaw {
                Text(latex)
                    .font(palette.codeFont)
                    .foregroundStyle(palette.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(HCLaTeXMathFormatter.format(latex))
                        .font(.system(size: 17, weight: .medium, design: .serif))
                        .foregroundStyle(palette.textPrimary)
                        .padding(.vertical, 4)
                }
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
    private static let nodeRegex = try? NSRegularExpression(pattern: #"([A-Za-z0-9_]+)\s*[\[\(\{]+\"?([^\"\]\)\}]+)\"?[\]\)\}]+"#)
    private static let arrowRegex = try? NSRegularExpression(
        pattern: #"([A-Za-z0-9_\u4e00-\u9fff]+)(?:\s*[\[\(\{][^\]\)\}]*[\]\)\}])?\s*(?:--?>|==?>|-\.->|->>|-->>)\s*(?:\|([^|]+)\|)?\s*([A-Za-z0-9_\u4e00-\u9fff]+)(?:\s*[\[\(\{][^\]\)\}]*[\]\)\}])?(?:\s*:\s*(.+))?"#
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
                    let lbl = ns.substring(with: m.range(at: 2)).trimmingCharacters(in: .whitespaces)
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
            let rawTo = ns.substring(with: match.range(at: 3))
            var label: String?
            if match.range(at: 2).location != NSNotFound {
                label = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
            } else if match.range(at: 4).location != NSNotFound {
                label = ns.substring(with: match.range(at: 4)).trimmingCharacters(in: .whitespaces)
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

struct HCMermaidDiagramCard: View {
    @Environment(\.hcPalette) private var palette
    let source: String
    @State private var showSource = false
    @State private var copied = false
    @State private var cachedEdges: [HCMermaidEdge] = []
    @State private var cachedTitle: String = "Mermaid 结构预览"

    var body: some View {
        let radius = max(10, palette.cardCornerRadius - 2)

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
                    showSource.toggle()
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
                                        .font(.system(size: 10, weight: .medium))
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
        .task(id: source) {
            // RFC-0003 P0-5: two regex passes over the whole diagram; keep them off the main actor.
            let source = source
            let parsed = await OffMainWork.run(priority: .userInitiated) {
                (HCMermaidParser.diagramKindTitle(source), HCMermaidParser.parseEdges(source))
            }
            guard !Task.isCancelled else { return }
            cachedTitle = parsed.0
            cachedEdges = parsed.1
        }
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
