import Foundation

/// Display-only adaptive short model names for narrow composer pills.
/// Never alters wire model IDs, picker menu rows, or VoiceOver accessibility labels.
public enum HCModelDisplayNamePolicy {
    /// Returns a shorter display-only candidate when a genuinely shorter, distinct name exists;
    /// returns `nil` when `displayName` is already compact (e.g. `"Opus 5.5"`, `"自动模型"`).
    public static func compactCandidate(for displayName: String) -> String? {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let compact = compactDisplayName(trimmed)
        guard !compact.isEmpty, compact != trimmed, compact.count < trimmed.count else {
            return nil
        }
        return compact
    }

    /// Produces a compact display label for narrow horizontal budgets while keeping the model
    /// recognizable. Supports both spaced display names (`"Gemini 4 Neon"` -> `"Neon"`,
    /// `"Gemini 3.8 Flash"` -> `"3.8 Flash"`, `"DeepSeek V4"` -> `"DS V4"`,
    /// `"GPT-6.2 Sol"` -> `"6.2 Sol"`, `"Claude Opus 4.6"` -> `"Opus 4.6"`) and raw hyphenated
    /// wire IDs (`"gemini-4-neon-high[1m]"` -> `"Neon"`, `"gemini-3.8-flash"` -> `"3.8 Flash"`,
    /// `"claude-opus-5-6"` -> `"Opus 5.6"`, `"gpt-6.3-astra"` -> `"6.3 Astra"`,
    /// `"deepseek-v4"` -> `"DS V4"`), stripping trailing effort/context-window suffixes so they
    /// never duplicate the adjacent effort pill.
    public static func compactDisplayName(_ displayName: String) -> String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let cleaned = stripTrailingContextBracket(trimmed)
        guard !cleaned.isEmpty else { return trimmed }

        if !cleaned.contains(where: \.isWhitespace), cleaned.contains("-") {
            return compactHyphenatedModelID(cleaned)
        }

        let words = cleaned.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return cleaned }

        return compactFamilyWords(words, fallback: cleaned)
    }

    private static func compactHyphenatedModelID(_ rawID: String) -> String {
        var tokens = rawID.split(separator: "-", omittingEmptySubsequences: true).map(String.init)
        guard !tokens.isEmpty else { return rawID }

        // Strip trailing 8-digit release date stamps (e.g. "20250514").
        if tokens.count >= 3, isEightDigitDateToken(tokens[tokens.count - 1]) {
            tokens.removeLast()
        }

        // Strip trailing reasoning-effort suffixes so narrow pills never repeat the adjacent `· 高` chip.
        if tokens.count >= 2 {
            let lastLower = tokens[tokens.count - 1].lowercased()
            let alwaysEffortSuffixes: Set<String> = ["low", "medium", "high", "xhigh"]
            if alwaysEffortSuffixes.contains(lastLower) {
                tokens.removeLast()
            } else if lastLower == "max", shouldStripTrailingMaxAsEffort(tokens: tokens) {
                tokens.removeLast()
            }
        }

        guard !tokens.isEmpty else { return rawID }

        let merged = mergeAdjacentIntegerVersionTokens(tokens)
        let firstLower = merged[0].lowercased()
        let knownFamilies: Set<String> = ["gemini", "claude", "gpt", "deepseek", "qwen"]
        if knownFamilies.contains(firstLower), merged.count >= 2 {
            let formatted = [merged[0]] + merged.dropFirst().map(formatHyphenatedToken)
            return compactFamilyWords(formatted, fallback: rawID)
        }

        // Unrecognized hyphenated ID: still return the suffix-stripped ID when shorter.
        return tokens.joined(separator: "-")
    }

    private static func compactFamilyWords(_ words: [String], fallback: String) -> String {
        guard !words.isEmpty else { return fallback }
        let firstLower = words[0].lowercased()

        // Gemini family:
        // - "Gemini 4 Neon" -> "Neon" (codename word after major integer version)
        // - "Gemini 3.8 Flash" / "Gemini 2.5 Pro" -> "3.8 Flash" / "2.5 Pro"
        if firstLower == "gemini", words.count >= 2 {
            let tail = Array(words.dropFirst())
            if tail.count >= 2,
               isPureIntegerToken(tail[0]),
               isDistinctCodename(tail[1]) {
                return tail.dropFirst().joined(separator: " ")
            }
            return tail.joined(separator: " ")
        }

        // DeepSeek family: "DeepSeek V4" -> "DS V4", "DeepSeek R1" -> "DS R1"
        if firstLower == "deepseek" {
            if words.count >= 2 {
                return "DS " + words.dropFirst().joined(separator: " ")
            }
            return "DS"
        }
        if firstLower.hasPrefix("deepseek-") {
            let suffix = String(words[0].dropFirst("deepseek-".count))
            if !suffix.isEmpty {
                let rest = words.dropFirst().joined(separator: " ")
                return rest.isEmpty ? "DS \(suffix)" : "DS \(suffix) \(rest)"
            }
        }

        // Claude family: "Claude Opus 4.6" -> "Opus 4.6", "Claude 3.7 Sonnet" -> "3.7 Sonnet"
        if firstLower == "claude", words.count >= 2 {
            return words.dropFirst().joined(separator: " ")
        }

        // GPT family: "GPT-6.2 Sol" -> "6.2 Sol", "GPT 5.4 Mini" -> "5.4 Mini"
        if firstLower.hasPrefix("gpt-"), words.count >= 2 {
            let ver = String(words[0].dropFirst("gpt-".count))
            if !ver.isEmpty {
                return ([ver] + words.dropFirst()).joined(separator: " ")
            }
        }
        if firstLower == "gpt", words.count >= 2 {
            return words.dropFirst().joined(separator: " ")
        }

        // Qwen family: "Qwen 3 Max" -> "Q3 Max", "Qwen 2.5 Coder" -> "Q2.5 Coder"
        if firstLower == "qwen", words.count >= 2 {
            let rest = words.dropFirst()
            if let firstRest = rest.first, firstRest.first?.isNumber == true {
                return "Q" + rest.joined(separator: " ")
            }
            return "Q " + rest.joined(separator: " ")
        }

        return fallback
    }

    private static func stripTrailingContextBracket(_ text: String) -> String {
        guard text.hasSuffix("]"), let openIdx = text.lastIndex(of: "["), openIdx > text.startIndex else {
            return text
        }
        let insideStart = text.index(after: openIdx)
        let insideEnd = text.index(before: text.endIndex)
        guard insideStart < insideEnd else { return text }
        let inner = text[insideStart..<insideEnd]
        let lower = inner.lowercased()
        guard let unit = lower.last, unit == "k" || unit == "m" else { return text }
        let digits = lower.dropLast()
        guard !digits.isEmpty, digits.allSatisfy({ $0.isNumber || $0 == "." }) else { return text }
        return text[..<openIdx].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func shouldStripTrailingMaxAsEffort(tokens: [String]) -> Bool {
        guard tokens.count >= 3 else { return false }
        let family = tokens[0].lowercased()
        // "qwen-3-max" uses "max" as the model tier name rather than an effort suffix.
        if family == "qwen" && tokens.count == 3 { return false }
        // Require at least one alphabetic tier/codename token between family and trailing "max"
        // (e.g. gemini-4-neon-max, claude-opus-5-6-max, gpt-6.3-astra-max).
        return tokens.dropFirst().dropLast().contains { token in
            token.first?.isLetter == true
        }
    }

    private static func mergeAdjacentIntegerVersionTokens(_ tokens: [String]) -> [String] {
        var result: [String] = []
        result.reserveCapacity(tokens.count)
        var index = 0
        while index < tokens.count {
            if index > 0,
               index + 1 < tokens.count,
               isShortVersionInteger(tokens[index]),
               isShortVersionInteger(tokens[index + 1]) {
                result.append("\(tokens[index]).\(tokens[index + 1])")
                index += 2
            } else {
                result.append(tokens[index])
                index += 1
            }
        }
        return result
    }

    private static func formatHyphenatedToken(_ token: String) -> String {
        guard let first = token.first else { return token }
        // Numbers and dotted versions ("3.8", "5.6", "4") stay untouched.
        if first.isNumber { return token }
        // Preserve tokens that already contain uppercase letters (e.g. "V4", "iOS").
        if token.contains(where: \.isUppercase) { return token }
        // Short version-letter tokens ("v4" -> "V4", "r1" -> "R1", "v3.2" -> "V3.2").
        let rest = token.dropFirst()
        if let second = rest.first, second.isNumber, first == "v" || first == "r" {
            return String(first).uppercased() + rest
        }
        // Standard lowercase words ("neon" -> "Neon", "flash" -> "Flash", "opus" -> "Opus").
        if token.allSatisfy(\.isLetter) {
            return String(first).uppercased() + rest
        }
        return token
    }

    private static func isShortVersionInteger(_ token: String) -> Bool {
        (1...2).contains(token.count) && token.allSatisfy(\.isNumber)
    }

    private static func isEightDigitDateToken(_ token: String) -> Bool {
        token.count == 8 && token.allSatisfy(\.isNumber)
    }

    private static func isPureIntegerToken(_ token: String) -> Bool {
        !token.isEmpty && token.allSatisfy(\.isNumber)
    }

    private static func isDistinctCodename(_ token: String) -> Bool {
        let lower = token.lowercased()
        let genericTiers: Set<String> = ["pro", "flash", "lite", "mini", "nano", "ultra", "max", "preview", "exp"]
        return !genericTiers.contains(lower) && token.first?.isLetter == true
    }
}
