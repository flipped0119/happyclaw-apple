import HappyClawCore
import Testing

@Suite("Account avatar: emoji or initial")
struct AccountAvatarTests {
    @Test func showsARealEmoji() {
        #expect(HCAccountAvatarContent(emoji: "🦊", displayName: "Alice", username: "a") == .emoji("🦊"))
        #expect(HCAccountAvatarContent(emoji: " 👩‍💻 ", displayName: nil, username: nil) == .emoji("👩‍💻"))
        #expect(HCAccountAvatarContent(emoji: "❤️", displayName: nil, username: nil) == .emoji("❤️"))
        #expect(HCAccountAvatarContent(emoji: "🇨🇳", displayName: nil, username: nil) == .emoji("🇨🇳"))
        #expect(HCAccountAvatarContent(emoji: "1️⃣", displayName: nil, username: nil) == .emoji("1️⃣"))
        #expect(HCAccountAvatarContent(emoji: "👍🏽", displayName: nil, username: nil) == .emoji("👍🏽"))
    }

    @Test func textPresentationLookalikesFallBack() {
        #expect(HCAccountAvatarContent(emoji: "\u{2764}", displayName: "ann", username: nil) == .initial("A")) // bare ❤
        #expect(HCAccountAvatarContent(emoji: "1\u{FE0F}", displayName: "ann", username: nil) == .initial("A"))
        #expect(HCAccountAvatarContent(emoji: "\u{1F1E6}", displayName: "ann", username: nil) == .initial("A")) // lone 🇦
        #expect(HCAccountAvatarContent(emoji: "A\u{20E3}", displayName: "ann", username: nil) == .initial("A")) // not a keycap
    }

    @Test func symbolsAndTextFallBackToTheInitial() {
        // The demo account's "✦" rendered as an orange star nobody could read as an avatar.
        #expect(HCAccountAvatarContent(emoji: "✦", displayName: "HappyClaw 体验官", username: "demo") == .initial("H"))
        #expect(HCAccountAvatarContent(emoji: "★", displayName: "bob", username: nil) == .initial("B"))
        #expect(HCAccountAvatarContent(emoji: "ab", displayName: "carol", username: nil) == .initial("C"))
        #expect(HCAccountAvatarContent(emoji: "🦊🦊", displayName: "dave", username: nil) == .initial("D"))
        #expect(HCAccountAvatarContent(emoji: "1", displayName: "erin", username: nil) == .initial("E"))
        #expect(HCAccountAvatarContent(emoji: "", displayName: "体验官", username: nil) == .initial("体"))
    }

    @Test func initialSkipsEmptyNamesAndPunctuation() {
        #expect(HCAccountAvatarContent.initial(displayName: "  ", username: "zoe") == "Z")
        #expect(HCAccountAvatarContent.initial(displayName: "「小明」", username: nil) == "小")
        #expect(HCAccountAvatarContent.initial(displayName: nil, username: nil) == "?")
        #expect(HCAccountAvatarContent.initial(displayName: "✦✦", username: "") == "?")
        #expect(HCAccountAvatarContent.initial(displayName: "ßen", username: nil) == "S")
    }

    @Test func acceptsOnlySixDigitHexColours() {
        #expect(HCAccountAvatarContent.normalizedHexColor("#c96442") == "#C96442")
        #expect(HCAccountAvatarContent.normalizedHexColor(" C96442 ") == "#C96442")
        #expect(HCAccountAvatarContent.normalizedHexColor("#fff") == nil)
        #expect(HCAccountAvatarContent.normalizedHexColor("orange") == nil)
        #expect(HCAccountAvatarContent.normalizedHexColor("#GG6442") == nil)
        #expect(HCAccountAvatarContent.normalizedHexColor(nil) == nil)
        #expect(HCAccountAvatarContent.normalizedHexColor("#Ｃ96442") == nil) // full-width C
    }

    @Test func picksTheHigherContrastInitialColour() {
        #expect(!HCAccountAvatarContent.prefersDarkText(on: 0.05)) // dark fill → white initial
        #expect(HCAccountAvatarContent.prefersDarkText(on: 0.9)) // light fill → black initial
        #expect(!HCAccountAvatarContent.prefersDarkText(on: .nan))
    }
}
