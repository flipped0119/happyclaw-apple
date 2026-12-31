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
    /// recognizable (e.g., `"Gemini 4 Neon"` -> `"Neon"`, `"Gemini 3.8 Flash"` -> `"3.8 Flash"`,
    /// `"DeepSeek V4"` -> `"DS V4"`, `"GPT-6.2 Sol"` -> `"6.2 Sol"`, `"Claude Opus 4.6"` -> `"Opus 4.6"`).
    public static func compactDisplayName(_ displayName: String) -> String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }

        let words = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return trimmed }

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

        return trimmed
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
