import Foundation

// MARK: - Footnotes (`[^id]` + `[^id]: body`)

public enum HCMarkdownFootnotes {
    public struct Footnote: Sendable, Equatable, Identifiable {
        public let id: String
        public let number: Int
        public let body: String

        public init(id: String, number: Int, body: String) {
            self.id = id
            self.number = number
            self.body = body
        }
    }

    public struct Result: Sendable, Equatable {
        public let text: String
        public let footnotes: [Footnote]

        public init(text: String, footnotes: [Footnote]) {
            self.text = text
            self.footnotes = footnotes
        }

        public var orderedListMarkdown: String {
            footnotes.map { "\($0.number). \($0.body)" }.joined(separator: "\n")
        }
    }

    private static let definitionRegex = HCMarkdownRegex.make(#"^ {0,3}\[\^([^\]\s]+)\]:[ \t]?(.*)$"#)
    private static let referenceRegex = HCMarkdownRegex.make(#"\[\^([^\]\s]+)\](?!:)"#)
    private static let superscriptDigits: [Character] = ["⁰", "¹", "²", "³", "⁴", "⁵", "⁶", "⁷", "⁸", "⁹"]

    public static func superscriptNumber(_ n: Int) -> String {
        guard n > 0 else { return "" }
        return String(String(n).compactMap { $0.wholeNumberValue.map { superscriptDigits[$0] } })
    }

    /// Extracts `[^id]: body` definitions outside fenced code blocks (including indented continuation
    /// lines), replaces defined `[^id]` references in prose with Unicode superscripts (`¹²³`), and
    /// leaves undefined references untouched so streaming text never flickers.
    public static func extract(_ text: String) -> Result {
        guard text.contains("[^") else { return Result(text: text, footnotes: []) }

        let normalized = HCMarkdownRegex.normalizeLineEndings(text)
        let lines = normalized.components(separatedBy: "\n")
        var defs: [(id: String, body: String)] = []
        var kept: [String] = []
        var activeFence: (char: Character, count: Int)?
        var lastWasDef = false

        for line in lines {
            if let fence = activeFence {
                if HCMarkdownRegex.isClosingFence(line, char: fence.char, minCount: fence.count) {
                    activeFence = nil
                }
                lastWasDef = false
                kept.append(line)
                continue
            }
            if let opened = HCMarkdownRegex.openingFence(line) {
                activeFence = opened
                lastWasDef = false
                kept.append(line)
                continue
            }
            if let regex = definitionRegex {
                let ns = line as NSString
                if let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                   match.numberOfRanges >= 3 {
                    let id = ns.substring(with: match.range(at: 1))
                    let body = ns.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespaces)
                    defs.append((id: id, body: body))
                    lastWasDef = true
                    continue
                }
            }
            if lastWasDef, line.hasPrefix("  ") || line.hasPrefix("\t") {
                let continuation = line.trimmingCharacters(in: .whitespaces)
                if !continuation.isEmpty, !defs.isEmpty {
                    let lastIndex = defs.count - 1
                    defs[lastIndex].body = defs[lastIndex].body.isEmpty
                        ? continuation
                        : defs[lastIndex].body + " " + continuation
                    continue
                }
            }
            lastWasDef = false
            kept.append(line)
        }

        guard !defs.isEmpty else { return Result(text: text, footnotes: []) }

        let bodyByID = Dictionary(defs.map { ($0.id, $0.body) }, uniquingKeysWith: { first, _ in first })
        let known = Set(bodyByID.keys)
        var order: [String] = []
        var numberByID: [String: Int] = [:]
        var outLines: [String] = []
        outLines.reserveCapacity(kept.count)
        activeFence = nil

        for line in kept {
            if let fence = activeFence {
                if HCMarkdownRegex.isClosingFence(line, char: fence.char, minCount: fence.count) {
                    activeFence = nil
                }
                outLines.append(line)
                continue
            }
            if let opened = HCMarkdownRegex.openingFence(line) {
                activeFence = opened
                outLines.append(line)
                continue
            }
            guard line.contains("[^") else {
                outLines.append(line)
                continue
            }
            let replaced = HCMarkdownInlineHTML.outsideCode(line) { seg in
                HCMarkdownRegex.replace(referenceRegex, in: seg) { groups in
                    let id = groups[1]
                    guard known.contains(id) else { return groups[0] }
                    let num: Int
                    if let existing = numberByID[id] {
                        num = existing
                    } else {
                        order.append(id)
                        num = order.count
                        numberByID[id] = num
                    }
                    return superscriptNumber(num)
                }
            }
            outLines.append(replaced)
        }

        for def in defs where numberByID[def.id] == nil {
            order.append(def.id)
            numberByID[def.id] = order.count
        }

        while let last = outLines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            outLines.removeLast()
        }

        let footnotes = order.enumerated().map { offset, id in
            Footnote(id: id, number: offset + 1, body: bodyByID[id] ?? "")
        }
        return Result(text: outLines.joined(separator: "\n"), footnotes: footnotes)
    }
}

// MARK: - Reference Link Definitions (`[label]: url` + `[text][label]`)

public enum HCMarkdownLinkDefinitions {
    public struct Definition: Sendable, Equatable {
        public let label: String
        public let url: String
        public let title: String?

        public init(label: String, url: String, title: String? = nil) {
            self.label = label
            self.url = url
            self.title = title
        }
    }

    private static let definitionRegex = HCMarkdownRegex.make(
        #"^ {0,3}\[([^\]\^\n][^\]\n]*)\]:[ \t]*(?:<([^\s>]+)>|(\S+))(?:[ \t]+(?:"([^"]*)"|'([^']*)'|\(([^)]*)\)))?[ \t]*$"#
    )
    private static let fullRefLinkRegex = HCMarkdownRegex.make(
        #"(!?)\[([^\]\n]+)\]\[([^\]\n]*)\]"#
    )
    private static let shortcutRefLinkRegex = HCMarkdownRegex.make(
        #"(?<![\\\]A-Za-z0-9_])(!?)\[([^\]\^\n][^\]\n]*)\](?![(\[:])"#
    )

    private static let codeSpanSentinelStart: Character = "\u{10FF20}"
    private static let codeSpanSentinelEnd: Character = "\u{10FF21}"

    /// Returns true when `text` contains at least one `[label]: url` definition AND at least one
    /// reference usage outside fenced code blocks matching a defined label.
    public static func hasActiveReferenceUsage(in text: String) -> Bool {
        guard text.contains("]:") else { return false }
        let normalized = HCMarkdownRegex.normalizeLineEndings(text)
        let lines = normalized.components(separatedBy: "\n")
        var definitions: Set<String> = []
        var bodyLines: [String] = []
        var activeFence: (char: Character, count: Int)?

        for line in lines {
            if let fence = activeFence {
                if HCMarkdownRegex.isClosingFence(line, char: fence.char, minCount: fence.count) {
                    activeFence = nil
                }
                continue
            }
            if let opened = HCMarkdownRegex.openingFence(line) {
                activeFence = opened
                continue
            }
            if let def = parseDefinition(line) {
                definitions.insert(normalizeLabel(def.label))
                continue
            }
            if line.utf8.contains(UInt8(ascii: "[")) {
                bodyLines.append(line)
            }
        }
        guard !definitions.isEmpty, !bodyLines.isEmpty else { return false }

        for line in bodyLines {
            let (shielded, held) = shieldInlineCodeSpans(line)
            if let fullRegex = fullRefLinkRegex {
                let ns = shielded as NSString
                for match in fullRegex.matches(in: shielded, range: NSRange(location: 0, length: ns.length)) where match.numberOfRanges >= 4 {
                    let display = ns.substring(with: match.range(at: 2))
                    let rawLabel = ns.substring(with: match.range(at: 3))
                    let effective = rawLabel.isEmpty ? restoreShieldedCodeSpans(display, held: held) : rawLabel
                    if definitions.contains(normalizeLabel(effective)) { return true }
                }
            }
            if let shortRegex = shortcutRefLinkRegex {
                let ns = shielded as NSString
                for match in shortRegex.matches(in: shielded, range: NSRange(location: 0, length: ns.length)) where match.numberOfRanges >= 3 {
                    let label = restoreShieldedCodeSpans(ns.substring(with: match.range(at: 2)), held: held)
                    if definitions.contains(normalizeLabel(label)) { return true }
                }
            }
        }
        return false
    }

    private static func shieldInlineCodeSpans(_ line: String) -> (shielded: String, held: [String]) {
        guard line.utf8.contains(UInt8(ascii: "`")) else { return (line, []) }
        let chars = Array(line)
        let n = chars.count
        var out = ""
        out.reserveCapacity(line.count)
        var held: [String] = []
        var i = 0
        while i < n {
            if chars[i] == "\\" && i + 1 < n {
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
                    let idx = held.count
                    held.append(String(chars[i ..< closeEnd]))
                    out.append("\(codeSpanSentinelStart)\(idx)\(codeSpanSentinelEnd)")
                    i = closeEnd
                    continue
                }
                out.append(contentsOf: chars[i ..< runEnd])
                i = runEnd
                continue
            }
            out.append(chars[i])
            i += 1
        }
        return (out, held)
    }

    private static func restoreShieldedCodeSpans(_ text: String, held: [String]) -> String {
        guard !held.isEmpty, text.contains(codeSpanSentinelStart) else { return text }
        var out = ""
        out.reserveCapacity(text.count)
        var i = text.startIndex
        while i < text.endIndex {
            if text[i] == codeSpanSentinelStart {
                let digitsStart = text.index(after: i)
                var scan = digitsStart
                while scan < text.endIndex, text[scan].isASCII, text[scan].isNumber {
                    scan = text.index(after: scan)
                }
                if scan > digitsStart, scan < text.endIndex, text[scan] == codeSpanSentinelEnd,
                   let idx = Int(text[digitsStart ..< scan]),
                   held.indices.contains(idx) {
                    out.append(held[idx])
                    i = text.index(after: scan)
                    continue
                }
            }
            out.append(text[i])
            i = text.index(after: i)
        }
        return out
    }

    /// Hard ceiling on cumulative byte growth added by expanding reference links so pathological
    /// many-references-to-one-long-URL inputs cannot amplify memory before parsing.
    public static let maxExpansionGrowthBytes = 262_144
    /// Hard ceiling on a single reference-link definition destination URL (8 KiB).
    public static let maxDefinitionURLBytes = 8_192

    /// Parses `[label]: url` definitions outside fenced code blocks and expands `[text][label]`,
    /// `[label][]`, and defined `[label]` reference links before block splitting.
    ///
    /// Only definitions whose label actually participates in at least one resolved reference are
    /// removed; unreferenced `[label]: value` lines (such as `[状态]: 完成` or `[INFO]: ok`) stay verbatim.
    public static func resolve(_ text: String, maxGrowthBytes: Int = maxExpansionGrowthBytes) -> String {
        guard text.contains("]:") else { return text }

        let normalized = HCMarkdownRegex.normalizeLineEndings(text)
        let lines = normalized.components(separatedBy: "\n")
        var definitions: [String: Definition] = [:]
        var definitionKeyByLine: [Int: String] = [:]
        var activeFence: (char: Character, count: Int)?

        for (index, line) in lines.enumerated() {
            if let fence = activeFence {
                if HCMarkdownRegex.isClosingFence(line, char: fence.char, minCount: fence.count) {
                    activeFence = nil
                }
                continue
            }
            if let opened = HCMarkdownRegex.openingFence(line) {
                activeFence = opened
                continue
            }
            if let def = parseDefinition(line) {
                let key = normalizeLabel(def.label)
                if definitions[key] == nil {
                    definitions[key] = def
                }
                definitionKeyByLine[index] = key
            }
        }

        guard !definitions.isEmpty else { return text }

        var processedLines: [String] = []
        processedLines.reserveCapacity(lines.count)
        var usedKeys: Set<String> = []
        activeFence = nil
        var remainingGrowthBudget = max(0, maxGrowthBytes)
        var budgetExhausted = false

        func boundedExpansion(key: String, original: String, replacement: String) -> String {
            let growth = replacement.utf8.count - original.utf8.count
            if growth <= 0 {
                usedKeys.insert(key)
                return replacement
            }
            guard !budgetExhausted, growth <= remainingGrowthBudget else {
                budgetExhausted = true
                return original
            }
            remainingGrowthBudget -= growth
            usedKeys.insert(key)
            return replacement
        }

        for (index, line) in lines.enumerated() {
            if let fence = activeFence {
                if HCMarkdownRegex.isClosingFence(line, char: fence.char, minCount: fence.count) {
                    activeFence = nil
                }
                processedLines.append(line)
                continue
            }
            if let opened = HCMarkdownRegex.openingFence(line) {
                activeFence = opened
                processedLines.append(line)
                continue
            }
            if definitionKeyByLine[index] != nil {
                processedLines.append(line)
                continue
            }
            guard !budgetExhausted, line.utf8.contains(UInt8(ascii: "[")) else {
                processedLines.append(line)
                continue
            }
            let (shielded, held) = shieldInlineCodeSpans(line)
            var step = HCMarkdownRegex.replace(fullRefLinkRegex, in: shielded) { groups in
                let bang = groups[1]
                let display = groups[2]
                let rawLabel = groups[3].isEmpty ? restoreShieldedCodeSpans(display, held: held) : groups[3]
                let key = normalizeLabel(rawLabel)
                guard let def = definitions[key] else {
                    return groups[0]
                }
                return boundedExpansion(key: key, original: groups[0], replacement: "\(bang)[\(display)](\(def.url))")
            }
            if !budgetExhausted {
                step = HCMarkdownRegex.replace(shortcutRefLinkRegex, in: step) { groups in
                    let bang = groups[1]
                    let label = groups[2]
                    let restoredLabel = restoreShieldedCodeSpans(label, held: held)
                    let key = normalizeLabel(restoredLabel)
                    guard let def = definitions[key] else {
                        return groups[0]
                    }
                    return boundedExpansion(key: key, original: groups[0], replacement: "\(bang)[\(label)](\(def.url))")
                }
            }
            processedLines.append(restoreShieldedCodeSpans(step, held: held))
        }

        guard !usedKeys.isEmpty else { return text }

        var outLines: [String] = []
        outLines.reserveCapacity(processedLines.count)
        for (index, line) in processedLines.enumerated() {
            if let key = definitionKeyByLine[index], usedKeys.contains(key) {
                continue
            }
            outLines.append(line)
        }

        while let last = outLines.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            outLines.removeLast()
        }
        return outLines.joined(separator: "\n")
    }

    public static func parseDefinition(_ line: String) -> Definition? {
        guard line.contains("]:"), let regex = definitionRegex else { return nil }
        let ns = line as NSString
        guard let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
              match.numberOfRanges >= 7 else { return nil }
        let label = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty else { return nil }
        let angleRange = match.range(at: 2)
        let bareRange = match.range(at: 3)
        let rawURL: String
        if angleRange.location != NSNotFound {
            rawURL = ns.substring(with: angleRange)
        } else if bareRange.location != NSNotFound {
            rawURL = ns.substring(with: bareRange)
        } else {
            return nil
        }
        guard rawURL.utf8.count <= maxDefinitionURLBytes, isAllowedReferenceDestination(rawURL) else { return nil }
        let title: String? = (4 ... 6).lazy.compactMap { idx -> String? in
            let r = match.range(at: idx)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }.first
        return Definition(label: label, url: rawURL, title: title)
    }

    private static func normalizeLabel(_ raw: String) -> String {
        raw.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
    }

    private static func isAllowedReferenceDestination(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if trimmed.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            return false
        }
        if let colon = trimmed.firstIndex(of: ":") {
            let prefix = String(trimmed[..<colon])
            let looksLikeScheme = !prefix.isEmpty
                && prefix.first?.isLetter == true
                && prefix.allSatisfy { $0.isLetter || $0.isNumber || $0 == "+" || $0 == "." || $0 == "-" }
            if looksLikeScheme {
                let lower = prefix.lowercased()
                return lower == "http" || lower == "https" || lower == "mailto"
            }
        }
        return true
    }
}

// MARK: - TeX vs. Natural Language Prose Guard

/// Distinguishes natural language inside escaped `\[...\]` / `\(...\)` brackets (such as
/// `note=\[Storage constraints\]` or consecutive CJK prose) from genuine LaTeX formulas so
/// CommonMark-escaped brackets are never misclassified as math.
public enum HCTeXProseGuard {
    private static let texMetacharacters: Set<Character> = [
        "\\", "^", "_", "{", "}", "=", "+", "<", ">", "|", "&", "$",
    ]

    public static func isProse(_ text: some StringProtocol) -> Bool {
        let s = String(text)
        if s.contains(where: { texMetacharacters.contains($0) }) { return false }

        var spacelessRun = 0
        for scalar in s.unicodeScalars {
            if isSpacelessScript(scalar) {
                spacelessRun += 1
                if spacelessRun >= 2 { return true }
            } else {
                spacelessRun = 0
            }
        }

        var wordCount = 0
        var hasThreeLetterWord = false
        for field in s.split(whereSeparator: \.isWhitespace) {
            var letterCount = 0
            for scalar in trimOuterPunctuation(field.unicodeScalars) {
                if isLetter(scalar) {
                    letterCount += 1
                } else if scalar != "'" && scalar != "-" && scalar != "\u{2019}" {
                    letterCount = 0
                    break
                }
            }
            if letterCount >= 4 { return true }
            if letterCount >= 2 {
                wordCount += 1
                if letterCount == 3 { hasThreeLetterWord = true }
            }
        }
        return wordCount >= 2 && hasThreeLetterWord
    }

    /// True when a line starting with `\[` opens a display-math block rather than escaped prose.
    public static func opensBracketMath(_ line: String) -> Bool {
        let bare = line.trimmingCharacters(in: .whitespaces)
        guard bare.hasPrefix("\\[") else { return false }
        var body = bare.dropFirst(2)
        if let close = body.range(of: "\\]") {
            body = body[..<close.lowerBound]
        }
        return !isProse(body)
    }

    private static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter:
            true
        default:
            false
        }
    }

    private static func isPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .connectorPunctuation, .dashPunctuation, .openPunctuation, .closePunctuation,
             .initialPunctuation, .finalPunctuation, .otherPunctuation:
            true
        default:
            false
        }
    }

    private static func trimOuterPunctuation(_ scalars: Substring.UnicodeScalarView) -> Substring.UnicodeScalarView {
        var view = scalars
        while let first = view.first, isPunctuation(first) { view.removeFirst() }
        while let last = view.last, isPunctuation(last) { view.removeLast() }
        return view
    }

    /// Han, kana, and Hangul scripts written without spaces between words.
    private static func isSpacelessScript(_ scalar: Unicode.Scalar) -> Bool {
        guard isLetter(scalar) else { return false }
        return switch scalar.value {
        case 0x3040 ... 0x30FF, 0x31F0 ... 0x31FF, 0xFF66 ... 0xFF9F,
             0x3400 ... 0x4DBF, 0x4E00 ... 0x9FFF, 0xF900 ... 0xFAFF, 0x20000 ... 0x323AF,
             0x1100 ... 0x11FF, 0x3130 ... 0x318F, 0xAC00 ... 0xD7AF:
            true
        default:
            false
        }
    }
}
