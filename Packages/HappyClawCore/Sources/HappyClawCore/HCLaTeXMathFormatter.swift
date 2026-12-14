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
    static let cache = TextMemo<String>(
        capacity: 256,
        maxTotalCost: 2 * 1_024 * 1_024,
        maxEntryCost: maximumSourceBytes * costPerSourceByte
    )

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
