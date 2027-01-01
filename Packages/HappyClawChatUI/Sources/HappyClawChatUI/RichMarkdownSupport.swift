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

// MARK: - Native Offline Multi-Language Syntax Highlighter (Alma NativeHighlighter Parity)

/// Fast, zero-dependency offline syntax highlighter with precompiled static regexes,
/// linear-time block/HTML comment scanning, and binary-searched string-literal comment
/// protection up to `maxHighlightBytes` (65,536 bytes). Unknown languages render unstyled.
public enum HCSyntaxHighlighter {
    /// Maximum UTF-8 byte length highlighted in a single block (Alma parity: 64 KiB).
    public static let maxHighlightBytes = 65_536

    private static let keywordSets: [String: [String]] = [
        "swift": ["import", "struct", "class", "enum", "protocol", "extension", "func", "let", "var", "if", "else", "guard", "switch", "case", "default", "for", "while", "in", "return", "async", "await", "throws", "try", "catch", "public", "private", "internal", "fileprivate", "static", "final", "nonisolated", "some", "any", "true", "false", "nil", "self", "Self", "init", "defer", "weak", "actor", "where", "typealias"],
        "typescript": ["import", "export", "from", "const", "let", "var", "function", "async", "await", "return", "if", "else", "switch", "case", "for", "while", "try", "catch", "finally", "throw", "new", "class", "interface", "type", "enum", "extends", "implements", "public", "private", "readonly", "typeof", "instanceof", "true", "false", "null", "undefined"],
        "python": ["import", "from", "as", "def", "class", "async", "await", "return", "yield", "if", "elif", "else", "for", "while", "in", "try", "except", "finally", "raise", "with", "lambda", "pass", "break", "continue", "True", "False", "None", "and", "or", "not", "is"],
        "bash": ["if", "then", "else", "elif", "fi", "for", "do", "done", "while", "case", "esac", "in", "function", "local", "export", "set", "exit", "return", "echo", "cd", "grep", "awk", "sed", "true", "false"],
        "rust": ["use", "mod", "pub", "fn", "let", "mut", "struct", "enum", "trait", "impl", "for", "in", "while", "loop", "if", "else", "match", "return", "async", "await", "where", "const", "static", "true", "false", "Some", "None", "Ok", "Err"],
        "go": ["package", "import", "func", "type", "struct", "interface", "var", "const", "if", "else", "for", "range", "switch", "case", "default", "return", "go", "defer", "select", "chan", "map", "true", "false", "nil"],
        "sql": ["SELECT", "FROM", "WHERE", "JOIN", "LEFT", "RIGHT", "INNER", "ON", "GROUP", "BY", "ORDER", "LIMIT", "INSERT", "INTO", "VALUES", "UPDATE", "SET", "DELETE", "CREATE", "TABLE", "INDEX", "AND", "OR", "NOT", "NULL", "AS", "DISTINCT", "COUNT"],
        "c": ["auto", "break", "case", "char", "const", "continue", "default", "do", "double", "else", "enum", "extern", "float", "for", "goto", "if", "inline", "int", "long", "register", "return", "short", "signed", "sizeof", "static", "struct", "switch", "typedef", "union", "unsigned", "void", "volatile", "while", "bool", "true", "false", "nullptr", "NULL", "class", "namespace", "using", "template", "typename", "virtual", "override", "final", "public", "private", "protected", "new", "delete", "try", "catch", "throw", "constexpr", "noexcept", "explicit", "operator", "this", "YES", "NO", "nil", "id", "SEL", "IMP", "BOOL", "self", "super"],
        "java": ["abstract", "assert", "boolean", "break", "byte", "case", "catch", "char", "class", "const", "continue", "default", "do", "double", "else", "enum", "extends", "final", "finally", "float", "for", "if", "implements", "import", "instanceof", "int", "interface", "long", "native", "new", "package", "private", "protected", "public", "record", "return", "sealed", "short", "static", "strictfp", "super", "switch", "synchronized", "this", "throw", "throws", "transient", "try", "var", "void", "volatile", "while", "yield", "true", "false", "null"],
        "kotlin": ["as", "break", "class", "companion", "const", "continue", "data", "do", "else", "enum", "false", "finally", "for", "fun", "if", "import", "in", "infix", "init", "inline", "interface", "internal", "is", "lateinit", "null", "object", "open", "operator", "out", "override", "package", "private", "protected", "public", "reified", "return", "sealed", "super", "suspend", "this", "throw", "true", "try", "typealias", "val", "var", "vararg", "when", "while"],
        "csharp": ["abstract", "as", "async", "await", "base", "bool", "break", "byte", "case", "catch", "char", "checked", "class", "const", "continue", "decimal", "default", "delegate", "do", "double", "else", "enum", "event", "explicit", "extern", "false", "finally", "fixed", "float", "for", "foreach", "goto", "if", "implicit", "in", "int", "interface", "internal", "is", "lock", "long", "namespace", "new", "null", "object", "operator", "out", "override", "params", "partial", "private", "protected", "public", "readonly", "record", "ref", "return", "sbyte", "sealed", "short", "sizeof", "stackalloc", "static", "string", "struct", "switch", "this", "throw", "true", "try", "typeof", "uint", "ulong", "unchecked", "unsafe", "ushort", "using", "var", "virtual", "void", "volatile", "where", "while", "yield"],
        "toml": ["true", "false"],
    ]

    // Precompiled static regexes — zero compilation inside SwiftUI `body` and O(N) non-backtracking patterns.
    private static let funcNameRegex = try? NSRegularExpression(pattern: "\\b([a-z_][A-Za-z0-9_]*)(?=\\s*\\()", options: [.anchorsMatchLines])
    private static let attributeRegex = try? NSRegularExpression(pattern: "@[A-Za-z_][A-Za-z0-9_]*", options: [.anchorsMatchLines])
    private static let cPreprocessorRegex = try? NSRegularExpression(pattern: "^\\s*#[A-Za-z_]+\\b", options: [.anchorsMatchLines])
    private static let csharpAttributeRegex = try? NSRegularExpression(pattern: "^\\s*\\[[A-Za-z_][A-Za-z0-9_.]*(?:\\([^\\n)]*\\))?\\]", options: [.anchorsMatchLines])
    private static let typeRegex = try? NSRegularExpression(pattern: "\\b[A-Z][A-Za-z0-9_]{2,}\\b", options: [.anchorsMatchLines])
    private static let numberRegex = try? NSRegularExpression(pattern: "\\b(?:0x[0-9A-Fa-f]+|\\d+(?:\\.\\d+)?)\\b", options: [.anchorsMatchLines])
    private static let jsonKeyRegex = try? NSRegularExpression(pattern: "\"[^\"\\n]+\"(?=\\s*:)", options: [.anchorsMatchLines])
    private static let yamlKeyRegex = try? NSRegularExpression(pattern: "^\\s*[A-Za-z0-9_.-]+(?=\\s*:)", options: [.anchorsMatchLines])
    private static let doubleStringRegex = try? NSRegularExpression(pattern: "\"(?:\\\\.|[^\"\\\\\\n])*+\"", options: [.anchorsMatchLines])
    private static let singleStringRegex = try? NSRegularExpression(pattern: "'(?:\\\\.|[^'\\\\\\n])*+'", options: [.anchorsMatchLines])
    private static let rustCharLiteralRegex = try? NSRegularExpression(pattern: "'(?:\\\\(?:u\\{[0-9A-Fa-f]+\\}|x[0-9A-Fa-f]{2}|.)|[^'\\\\\\n])'", options: [.anchorsMatchLines])
    private static let hashMarkerRegex = try? NSRegularExpression(pattern: "#")
    private static let tomlCommentMarkerRegex = try? NSRegularExpression(pattern: "[#;]")
    private static let sqlMarkerRegex = try? NSRegularExpression(pattern: "--")
    private static let slashMarkerRegex = try? NSRegularExpression(pattern: "//")
    // HTML/XML/SVG
    private static let htmlTagNameRegex = try? NSRegularExpression(pattern: "</?([A-Za-z][A-Za-z0-9_:-]*)")
    private static let htmlAttributeRegex = try? NSRegularExpression(pattern: "\\b([A-Za-z_:][A-Za-z0-9_.:-]*)(?=\\s*=)")
    private static let htmlDoctypeRegex = try? NSRegularExpression(pattern: "<!DOCTYPE[^>\\n]*>", options: [.caseInsensitive])
    // CSS/SCSS
    private static let cssAtRuleRegex = try? NSRegularExpression(pattern: "@[A-Za-z_-][A-Za-z0-9_-]*", options: [.anchorsMatchLines])
    private static let cssSelectorRegex = try? NSRegularExpression(pattern: "(?:^|[\\s,{>~+])([.#][A-Za-z_-][A-Za-z0-9_-]*)", options: [.anchorsMatchLines])
    private static let cssPropertyRegex = try? NSRegularExpression(pattern: "^\\s*([A-Za-z-][A-Za-z0-9_-]*)(?=\\s*:)", options: [.anchorsMatchLines])
    private static let cssNumberRegex = try? NSRegularExpression(pattern: "(?:#[0-9A-Fa-f]{3,8}\\b|\\b\\d+(?:\\.\\d+)?(?:px|em|rem|vh|vw|%|s|ms|deg|fr)?\\b)", options: [.anchorsMatchLines])
    private static let cssFuncRegex = try? NSRegularExpression(pattern: "\\b([a-zA-Z_-][a-zA-Z0-9_-]*)(?=\\()", options: [.anchorsMatchLines])
    // TOML/INI
    private static let tomlSectionRegex = try? NSRegularExpression(pattern: "^\\s*\\[+[^\\]\\n]+\\]+", options: [.anchorsMatchLines])
    private static let tomlKeyRegex = try? NSRegularExpression(pattern: "^\\s*([A-Za-z0-9_.-]+)(?=\\s*=)", options: [.anchorsMatchLines])
    // Markdown
    private static let markdownHeadingRegex = try? NSRegularExpression(pattern: "^\\s*#{1,6}\\s+.*$", options: [.anchorsMatchLines])
    private static let markdownFenceRegex = try? NSRegularExpression(pattern: "^\\s*```.*$", options: [.anchorsMatchLines])
    private static let markdownInlineCodeRegex = try? NSRegularExpression(pattern: "`[^`\\n]+`", options: [.anchorsMatchLines])
    private static let markdownLinkRegex = try? NSRegularExpression(pattern: "\\[[^\\]\\n]+\\]\\([^)\\n]+\\)", options: [.anchorsMatchLines])
    private static let markdownBoldRegex = try? NSRegularExpression(pattern: "\\*\\*[^*\\n]+\\*\\*", options: [.anchorsMatchLines])
    private static let markdownQuoteRegex = try? NSRegularExpression(pattern: "^\\s*>.*$", options: [.anchorsMatchLines])
    private static let markdownListRegex = try? NSRegularExpression(pattern: "^\\s*(?:[-*+]|\\d+\\.)(?=\\s)", options: [.anchorsMatchLines])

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
        case "ts", "tsx", "typescript", "js", "jsx", "javascript", "mjs", "cjs": return "typescript"
        case "py", "python", "python3": return "python"
        case "sh", "zsh", "bash", "shell": return "bash"
        case "rs", "rust": return "rust"
        case "golang", "go": return "go"
        case "sql", "sqlite", "postgres", "postgresql": return "sql"
        case "json", "jsonc": return "json"
        case "yaml", "yml": return "yaml"
        case "swift": return "swift"
        case "html", "htm", "xml", "svg", "xhtml", "plist": return "html"
        case "css", "scss", "sass", "less": return "css"
        case "c", "h", "cpp", "cc", "cxx", "hpp", "hh", "c++", "objc", "objective-c", "objectivec", "m", "mm": return "c"
        case "java": return "java"
        case "kt", "kts", "kotlin": return "kotlin"
        case "cs", "csharp", "c#": return "csharp"
        case "toml", "ini", "cfg", "conf": return "toml"
        case "md", "markdown", "mdx": return "markdown"
        default: return nil
        }
    }

    public enum TokenKind: Sendable, Equatable {
        case keyword
        case string
        case comment
        case number
        case type
        case funcName
        case attribute
    }

    public struct TokenSpan: Sendable, Equatable {
        public let range: NSRange
        public let kind: TokenKind
    }

    /// Pure Sendable tokenizer safe to run off the main actor.
    public nonisolated static func tokenize(_ code: String, language: String) -> [TokenSpan] {
        guard let lang = canonicalLanguage(language), code.utf8.count <= Self.maxHighlightBytes else {
            return []
        }

        let nsText = code as NSString
        let fullRange = NSRange(location: 0, length: nsText.length)
        var spans: [TokenSpan] = []

        func collect(regex: NSRegularExpression?, kind: TokenKind, captureGroup: Int = 0) {
            guard let regex else { return }
            for match in regex.matches(in: code, range: fullRange) {
                let target = captureGroup < match.numberOfRanges ? match.range(at: captureGroup) : match.range
                if target.location != NSNotFound, target.length > 0 {
                    spans.append(TokenSpan(range: target, kind: kind))
                }
            }
        }

        if lang == "markdown" {
            collect(regex: markdownListRegex, kind: .attribute)
            collect(regex: markdownBoldRegex, kind: .type)
            collect(regex: markdownLinkRegex, kind: .funcName)
            collect(regex: markdownInlineCodeRegex, kind: .string)
            collect(regex: markdownQuoteRegex, kind: .comment)
            collect(regex: markdownFenceRegex, kind: .comment)
            collect(regex: markdownHeadingRegex, kind: .keyword)
            return spans
        }

        if lang == "html" {
            collect(regex: htmlDoctypeRegex, kind: .attribute)
            collect(regex: htmlAttributeRegex, kind: .attribute, captureGroup: 1)
            collect(regex: htmlTagNameRegex, kind: .keyword, captureGroup: 1)
            let stringRanges = collectStrings(in: code, fullRange: fullRange, includeSingleQuotes: true, isRust: false, spans: &spans)
            collectDelimitedComments(
                in: nsText,
                open: "<!--",
                close: "-->",
                stringRanges: stringRanges,
                spans: &spans
            )
            return spans
        }

        if lang == "css" {
            collect(regex: cssFuncRegex, kind: .funcName, captureGroup: 1)
            collect(regex: cssSelectorRegex, kind: .type, captureGroup: 1)
            collect(regex: cssNumberRegex, kind: .number)
            collect(regex: cssPropertyRegex, kind: .attribute, captureGroup: 1)
            collect(regex: cssAtRuleRegex, kind: .keyword)
            let stringRanges = collectStrings(in: code, fullRange: fullRange, includeSingleQuotes: true, isRust: false, spans: &spans)
            collectDelimitedComments(in: nsText, open: "/*", close: "*/", stringRanges: stringRanges, spans: &spans)
            collectLineComments(in: code, nsText: nsText, markerRegex: slashMarkerRegex, stringRanges: stringRanges, spans: &spans)
            return spans
        }

        if lang == "toml" {
            collect(regex: numberRegex, kind: .number)
            collect(regex: tomlKeyRegex, kind: .attribute, captureGroup: 1)
            collect(regex: keywordRegexByLanguage[lang], kind: .keyword)
            collect(regex: tomlSectionRegex, kind: .keyword)
            let stringRanges = collectStrings(in: code, fullRange: fullRange, includeSingleQuotes: true, isRust: false, spans: &spans)
            collectLineComments(in: code, nsText: nsText, markerRegex: tomlCommentMarkerRegex, stringRanges: stringRanges, spans: &spans)
            return spans
        }

        // 1. Function names (`foo(`) — lowest precedence so keywords like `if (` win in step 4.
        let supportsFuncNames = lang != "json" && lang != "yaml" && lang != "bash" && lang != "sql"
        if supportsFuncNames {
            collect(regex: funcNameRegex, kind: .funcName, captureGroup: 1)
        }
        // 2. Types / UpperCamelCase identifiers
        if lang != "json" && lang != "yaml" && lang != "bash" {
            collect(regex: typeRegex, kind: .type)
        }
        // 3. Numbers
        collect(regex: numberRegex, kind: .number)
        // 4. Attributes / decorators / preprocessor directives
        if lang == "swift" || lang == "typescript" || lang == "python" || lang == "java" || lang == "kotlin" || lang == "c" || lang == "csharp" {
            collect(regex: attributeRegex, kind: .attribute)
        }
        if lang == "c" {
            collect(regex: cPreprocessorRegex, kind: .attribute)
        } else if lang == "csharp" {
            collect(regex: csharpAttributeRegex, kind: .attribute)
        }
        // 5. Language keywords (YAML keys here; JSON keys are applied after strings so string tokens never overwrite them)
        if lang == "yaml" {
            collect(regex: yamlKeyRegex, kind: .type)
        } else if lang != "json" {
            collect(regex: keywordRegexByLanguage[lang], kind: .keyword)
        }
        // 6. Strings (double & single quoted) — capture sorted spans so comments never match inside URLs like "https://..."
        let stringRanges = collectStrings(
            in: code,
            fullRange: fullRange,
            includeSingleQuotes: lang != "json",
            isRust: lang == "rust",
            spans: &spans
        )
        if lang == "json" {
            collect(regex: jsonKeyRegex, kind: .type)
        }
        // 7. Comments (highest precedence): linear block comments `/* ... */` + line comments outside strings
        if lang != "python" && lang != "bash" && lang != "yaml" && lang != "json" {
            collectDelimitedComments(in: nsText, open: "/*", close: "*/", stringRanges: stringRanges, spans: &spans)
        }
        let markerRegex: NSRegularExpression?
        if lang == "python" || lang == "bash" || lang == "yaml" {
            markerRegex = hashMarkerRegex
        } else if lang == "sql" {
            markerRegex = sqlMarkerRegex
        } else {
            markerRegex = slashMarkerRegex
        }
        collectLineComments(in: code, nsText: nsText, markerRegex: markerRegex, stringRanges: stringRanges, spans: &spans)

        return spans
    }

    private nonisolated static func collectStrings(
        in code: String,
        fullRange: NSRange,
        includeSingleQuotes: Bool,
        isRust: Bool,
        spans: inout [TokenSpan]
    ) -> [NSRange] {
        var stringRanges: [NSRange] = []
        if let doubleStringRegex {
            for m in doubleStringRegex.matches(in: code, range: fullRange) {
                stringRanges.append(m.range)
                spans.append(TokenSpan(range: m.range, kind: .string))
            }
        }
        if isRust, let rustCharLiteralRegex {
            // Rust lifetimes (`'a`, `'static`) are not strings; only match single-char literals.
            for m in rustCharLiteralRegex.matches(in: code, range: fullRange) {
                stringRanges.append(m.range)
                spans.append(TokenSpan(range: m.range, kind: .string))
            }
        } else if includeSingleQuotes, !isRust, let singleStringRegex {
            for m in singleStringRegex.matches(in: code, range: fullRange) {
                stringRanges.append(m.range)
                spans.append(TokenSpan(range: m.range, kind: .string))
            }
        }
        guard stringRanges.count > 1 else { return stringRanges }
        stringRanges.sort { lhs, rhs in
            if lhs.location != rhs.location { return lhs.location < rhs.location }
            return lhs.length > rhs.length
        }
        // Merge overlapping/nested intervals (e.g. single quotes inside double quotes) so binary search is exact.
        var merged: [NSRange] = []
        merged.reserveCapacity(stringRanges.count)
        for r in stringRanges {
            if let last = merged.last {
                let lastEnd = last.location + last.length
                let curEnd = r.location + r.length
                if r.location <= lastEnd {
                    if curEnd > lastEnd {
                        merged[merged.count - 1] = NSRange(location: last.location, length: curEnd - last.location)
                    }
                    continue
                }
            }
            merged.append(r)
        }
        return merged
    }

    private nonisolated static func isLocationInsideSortedRanges(_ loc: Int, ranges: [NSRange]) -> Bool {
        var low = 0
        var high = ranges.count - 1
        while low <= high {
            let mid = (low + high) >> 1
            let r = ranges[mid]
            if loc < r.location {
                high = mid - 1
            } else if loc >= r.location + r.length {
                low = mid + 1
            } else {
                return true
            }
        }
        return false
    }

    private nonisolated static func collectDelimitedComments(
        in nsText: NSString,
        open: String,
        close: String,
        stringRanges: [NSRange],
        spans: inout [TokenSpan]
    ) {
        let total = nsText.length
        var cursor = 0
        while cursor < total {
            let openRange = nsText.range(of: open, options: [], range: NSRange(location: cursor, length: total - cursor))
            guard openRange.location != NSNotFound else { break }
            if isLocationInsideSortedRanges(openRange.location, ranges: stringRanges) {
                cursor = openRange.location + openRange.length
                continue
            }
            let searchStart = openRange.location + openRange.length
            let closeRange = nsText.range(of: close, options: [], range: NSRange(location: searchStart, length: total - searchStart))
            guard closeRange.location != NSNotFound else { break }
            let end = closeRange.location + closeRange.length
            spans.append(TokenSpan(range: NSRange(location: openRange.location, length: end - openRange.location), kind: .comment))
            cursor = end
        }
    }

    private nonisolated static func collectLineComments(
        in code: String,
        nsText: NSString,
        markerRegex: NSRegularExpression?,
        stringRanges: [NSRange],
        spans: inout [TokenSpan]
    ) {
        guard let markerRegex else { return }
        var lineStart = 0
        while lineStart < nsText.length {
            let lineRange = nsText.lineRange(for: NSRange(location: lineStart, length: 0))
            let contentLen = lineRange.length
            let markers = markerRegex.matches(in: code, range: NSRange(location: lineRange.location, length: contentLen))
            for m in markers {
                let loc = m.range.location
                if isLocationInsideSortedRanges(loc, ranges: stringRanges) {
                    continue
                }
                let commentNS = NSRange(location: loc, length: (lineRange.location + contentLen) - loc)
                spans.append(TokenSpan(range: commentNS, kind: .comment))
                break
            }
            lineStart = lineRange.location + lineRange.length
        }
    }

    public static func render(code: String, spans: [TokenSpan], isDark: Bool) -> AttributedString {
        var attributed = AttributedString(code)
        guard !spans.isEmpty else { return attributed }

        let keywordColor = isDark ? Color(red: 0.80, green: 0.56, blue: 0.98) : Color(red: 0.58, green: 0.16, blue: 0.68)
        let stringColor = isDark ? Color(red: 0.55, green: 0.85, blue: 0.62) : Color(red: 0.10, green: 0.50, blue: 0.28)
        let commentColor = isDark ? Color(red: 0.52, green: 0.58, blue: 0.65) : Color(red: 0.45, green: 0.50, blue: 0.56)
        let numberColor = isDark ? Color(red: 0.96, green: 0.72, blue: 0.44) : Color(red: 0.74, green: 0.36, blue: 0.06)
        let typeColor = isDark ? Color(red: 0.45, green: 0.78, blue: 0.98) : Color(red: 0.08, green: 0.42, blue: 0.72)
        let funcNameColor = isDark ? Color(red: 0.42, green: 0.69, blue: 0.99) : Color(red: 0.15, green: 0.35, blue: 0.75)
        let attributeColor = isDark ? Color(red: 0.96, green: 0.56, blue: 0.52) : Color(red: 0.72, green: 0.22, blue: 0.18)

        for span in spans {
            guard let swiftRange = Range(span.range, in: code),
                  let attrRange = Range(swiftRange, in: attributed) else { continue }
            switch span.kind {
            case .keyword: attributed[attrRange].foregroundColor = keywordColor
            case .string: attributed[attrRange].foregroundColor = stringColor
            case .comment: attributed[attrRange].foregroundColor = commentColor
            case .number: attributed[attrRange].foregroundColor = numberColor
            case .type: attributed[attrRange].foregroundColor = typeColor
            case .funcName: attributed[attrRange].foregroundColor = funcNameColor
            case .attribute: attributed[attrRange].foregroundColor = attributeColor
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
