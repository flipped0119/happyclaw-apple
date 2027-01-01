import Foundation

/// Converts common LaTeX math syntax (`\frac`, `\sqrt`, Greek letters, operators, superscripts/subscripts)
/// into clean Unicode math typography using single-pass command tokenization so short command names
/// (`\le`, `\cdot`, `\to`) never corrupt longer commands (`\left`, `\leftarrow`, `\cdots`, `\top`).
public enum HCLaTeXMathFormatter {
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

    // 超长公式直接展示源码，不在视图求值时运行正则。
    private static let maximumSourceBytes = 4_096
    private static let costPerSourceByte = 4
    /// 整段文本超过该 UTF-8 字节预算时跳过行内公式拆分，直接保持原文，避免流式更新阻塞主线程。
    public static let maximumInlineInputBytes = 32_768
    /// 单段最多格式化的行内公式数量；超出预算后的公式保留源码文本，避免大量短公式放大解析与占位符开销。
    public static let maximumInlineFormulaCount = 128
    /// 单段累计格式化的行内公式源文本 UTF-8 字节预算。
    public static let maximumInlineFormulaTotalBytes = 16_384
    static let cache = TextMemo<String>(
        capacity: 256,
        maxTotalCost: 2 * 1_024 * 1_024,
        maxEntryCost: maximumSourceBytes * costPerSourceByte
    )

    public enum InlineSegment: Sendable, Equatable {
        case text(String)
        case math(raw: String, formatted: String)
    }

    private static let inlineMathSegmentRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: #"(?<!\\)\$(?!\s)((?:\\.|[^$\\\n])+)(?<!\s)\$(?!\d)|\\\((.+?)\\\)"#
    )

    /// Precomputes matching `)` indices for every `(` on the same line (respecting `\` escapes)
    /// in a single O(n) pass so repeated unclosed `](` sequences never trigger quadratic rescanning.
    private static func matchingParenMap(in chars: [Character]) -> [Int: Int] {
        var map: [Int: Int] = [:]
        var stack: [Int] = []
        var k = 0
        let n = chars.count
        while k < n {
            let c = chars[k]
            if c == "\n" {
                stack.removeAll(keepingCapacity: true)
                k += 1
                continue
            }
            if c == "\\", k + 1 < n {
                k += 2
                continue
            }
            if c == "(" {
                stack.append(k)
            } else if c == ")", let openIdx = stack.popLast() {
                map[openIdx] = k
            }
            k += 1
        }
        return map
    }

    /// Splits inline Markdown text into plain-text and inline-math segments (`$...$` and `\(...\)`),
    /// ignoring inline backtick code spans (`` `...` ``) and currency amounts (`$100 to $200`),
    /// while enforcing paragraph-level byte and formula-count budgets.
    public static func inlineSegments(in text: String) -> [InlineSegment] {
        guard text.utf8.count <= maximumInlineInputBytes,
              MarkdownReader.containsInlineMath(text),
              let regex = inlineMathSegmentRegex
        else {
            return [.text(text)]
        }

        // Partition around balanced backtick code spans and link destinations in O(n).
        var segments: [InlineSegment] = []
        let chars = Array(text)
        let n = chars.count
        let parenCloseByOpen = text.contains("](") ? matchingParenMap(in: chars) : [:]
        var unclosedBacktickLengths: Set<Int> = []
        var plainBuffer = ""
        var i = 0
        var remainingFormulaCount = maximumInlineFormulaCount
        var remainingFormulaBytes = maximumInlineFormulaTotalBytes

        func flushPlain() {
            guard !plainBuffer.isEmpty else { return }
            appendMathParsed(
                plainBuffer,
                into: &segments,
                regex: regex,
                remainingCount: &remainingFormulaCount,
                remainingBytes: &remainingFormulaBytes
            )
            plainBuffer.removeAll(keepingCapacity: true)
        }

        func appendLiteralText(_ literal: String) {
            guard !literal.isEmpty else { return }
            if case let .text(prev) = segments.last {
                segments[segments.count - 1] = .text(prev + literal)
            } else {
                segments.append(.text(literal))
            }
        }

        while i < n {
            if remainingFormulaCount <= 0 || remainingFormulaBytes <= 0 {
                flushPlain()
                appendLiteralText(String(chars[i ..< n]))
                break
            }
            if chars[i] == "\\", i + 1 < n {
                plainBuffer.append(chars[i])
                plainBuffer.append(chars[i + 1])
                i += 2
                continue
            }
            if chars[i] == "`" {
                var runEnd = i
                while runEnd < n, chars[runEnd] == "`" { runEnd += 1 }
                let len = runEnd - i
                var closeEnd: Int?
                if !unclosedBacktickLengths.contains(len) {
                    var scan = runEnd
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
                    if closeEnd == nil {
                        unclosedBacktickLengths.insert(len)
                    }
                }
                if let closeEnd {
                    flushPlain()
                    appendLiteralText(String(chars[i..<closeEnd]))
                    i = closeEnd
                    continue
                }
                plainBuffer.append(contentsOf: chars[i..<runEnd])
                i = runEnd
                continue
            }
            // Skip Markdown link/image destination `](url)` in O(1) via precomputed paren map
            // so `$...$` inside URLs is never parsed as math and unclosed `](` never degrades to O(n²).
            if chars[i] == "]", i + 1 < n, chars[i + 1] == "(", let closeParen = parenCloseByOpen[i + 1] {
                let closeEnd = closeParen + 1
                flushPlain()
                appendLiteralText(String(chars[i..<closeEnd]))
                i = closeEnd
                continue
            }
            // Skip Markdown autolinks `<https://...>` / `<mailto:...>` containing `$`.
            if chars[i] == "<" {
                var scan = i + 1
                var closeAngle: Int?
                while scan < n {
                    let c = chars[scan]
                    if c == ">" { closeAngle = scan; break }
                    if c.isWhitespace || c == "<" { break }
                    scan += 1
                }
                if let closeAngle {
                    let inner = String(chars[(i + 1)..<closeAngle])
                    if inner.contains("://") || inner.lowercased().hasPrefix("mailto:") {
                        flushPlain()
                        appendLiteralText(String(chars[i...closeAngle]))
                        i = closeAngle + 1
                        continue
                    }
                }
            }
            // Skip bare `http://` / `https://` URLs so `$...$` inside plain URLs is never masked as math.
            if (chars[i] == "h" || chars[i] == "H"),
               (i == 0 || !chars[i - 1].isLetter && !chars[i - 1].isNumber),
               let schemeLen = bareHTTPSchemeLength(chars, at: i)
            {
                var scan = i + schemeLen
                var parenDepth = 0
                while scan < n {
                    let c = chars[scan]
                    if c.isWhitespace || c == "<" || c == ">" || c == "\"" || c == "'" {
                        break
                    }
                    if c == "(" {
                        parenDepth += 1
                    } else if c == ")" {
                        if parenDepth == 0 { break }
                        parenDepth -= 1
                    } else if c == "]" {
                        break
                    }
                    scan += 1
                }
                while scan > i + schemeLen,
                      let last = chars[scan - 1].unicodeScalars.first,
                      ".,;:!?".unicodeScalars.contains(last)
                {
                    scan -= 1
                }
                if scan > i + schemeLen {
                    flushPlain()
                    appendLiteralText(String(chars[i..<scan]))
                    i = scan
                    continue
                }
            }
            plainBuffer.append(chars[i])
            i += 1
        }
        flushPlain()

        return segments.isEmpty ? [.text(text)] : segments
    }

    private static func bareHTTPSchemeLength(_ chars: [Character], at start: Int) -> Int? {
        let remaining = chars.count - start
        if remaining >= 8, String(chars[start ..< (start + 8)]).lowercased() == "https://" {
            return 8
        }
        if remaining >= 7, String(chars[start ..< (start + 7)]).lowercased() == "http://" {
            return 7
        }
        return nil
    }

    private static func appendMathParsed(
        _ chunk: String,
        into segments: inout [InlineSegment],
        regex: NSRegularExpression,
        remainingCount: inout Int,
        remainingBytes: inout Int
    ) {
        guard remainingCount > 0, remainingBytes > 0, MarkdownReader.hasInlineMathMarker(chunk) else {
            appendTextSegment(chunk, into: &segments)
            return
        }
        let ns = chunk as NSString
        var cursor = 0
        var foundAny = false
        regex.enumerateMatches(in: chunk, range: NSRange(location: 0, length: ns.length)) { match, _, stop in
            guard let match else { return }
            guard remainingCount > 0, remainingBytes > 0 else {
                stop.pointee = true
                return
            }
            let fullRange = match.range
            let isDollarMatch = match.range(at: 1).location != NSNotFound
            let innerRange = isDollarMatch ? match.range(at: 1) : match.range(at: 2)
            let raw = ns.substring(with: fullRange)
            let inner = innerRange.location != NSNotFound ? ns.substring(with: innerRange) : raw
            if !isDollarMatch, HCTeXProseGuard.isProse(inner) { return }
            guard canFormat(inner) else { return }
            let innerBytes = inner.utf8.count
            guard innerBytes <= remainingBytes else {
                remainingBytes = 0
                stop.pointee = true
                return
            }
            foundAny = true
            if fullRange.location > cursor {
                let prefix = ns.substring(with: NSRange(location: cursor, length: fullRange.location - cursor))
                appendTextSegment(prefix, into: &segments)
            }
            remainingCount -= 1
            remainingBytes -= innerBytes
            let formatted = format(inner)
            segments.append(.math(raw: raw, formatted: formatted))
            cursor = fullRange.location + fullRange.length
            if remainingCount == 0 || remainingBytes == 0 {
                stop.pointee = true
            }
        }
        guard foundAny else {
            appendTextSegment(chunk, into: &segments)
            return
        }
        if cursor < ns.length {
            appendTextSegment(ns.substring(from: cursor), into: &segments)
        }
    }

    private static func appendTextSegment(_ text: String, into segments: inout [InlineSegment]) {
        guard !text.isEmpty else { return }
        if case let .text(prev) = segments.last {
            segments[segments.count - 1] = .text(prev + text)
        } else {
            segments.append(.text(text))
        }
    }

    /// Strips outer math delimiters (`$$...$$`, `\[...\]`, `\(...\)`, `$...$`) and surrounding whitespace.
    public static func stripDelimiters(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("$$") && s.hasSuffix("$$") && s.count >= 4 {
            s = String(s.dropFirst(2).dropLast(2))
        } else if s.hasPrefix("\\[") && s.hasSuffix("\\]") && s.count >= 4 {
            s = String(s.dropFirst(2).dropLast(2))
        } else if s.hasPrefix("\\(") && s.hasSuffix("\\)") && s.count >= 4 {
            s = String(s.dropFirst(2).dropLast(2))
        } else if s.hasPrefix("$") && s.hasSuffix("$") && s.count >= 2 {
            s = String(s.dropFirst().dropLast())
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 是否在离线格式化的 UTF-8 字节预算内。
    public static func canFormat(_ latex: String) -> Bool {
        latex.utf8.count <= maximumSourceBytes
    }

    /// 超出预算时返回完整源码。
    public static func format(_ latex: String) -> String {
        format(latex, using: cache)
    }

    static func format(_ latex: String, using memo: TextMemo<String>) -> String {
        guard canFormat(latex) else { return latex }
        return memo.value(for: latex, cost: latex.utf8.count * costPerSourceByte) { render(latex) }
    }

    private static func render(_ latex: String) -> String {
        var s = latex.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("$$") && s.hasSuffix("$$") && s.count >= 4 {
            s = String(s.dropFirst(2).dropLast(2)).trimmingCharacters(in: .whitespacesAndNewlines)
        } else if s.hasPrefix("\\[") && s.hasSuffix("\\]") && s.count >= 4 {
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
