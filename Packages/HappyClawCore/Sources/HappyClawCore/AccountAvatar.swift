import Foundation

/// What the account avatar button draws: the user's chosen emoji, or the initial of their name.
///
/// The server's `avatar_emoji` is free text. A symbol such as "✦" (the demo account's) is not an
/// emoji: it renders as a small tinted glyph that reads as an unexplained icon, so only a
/// pictographic emoji is shown and anything else falls back to the initial.
public enum HCAccountAvatarContent: Equatable, Sendable {
    case emoji(String)
    case initial(String)

    public init(emoji: String?, displayName: String?, username: String?) {
        let trimmed = emoji?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let first = trimmed.first, trimmed.count == 1, Self.isPictographic(first) {
            self = .emoji(trimmed)
            return
        }
        self = .initial(Self.initial(displayName: displayName, username: username))
    }

    /// First letter of the display name, else of the username, upper-cased; "?" when both are empty.
    public static func initial(displayName: String?, username: String?) -> String {
        for candidate in [displayName, username] {
            let name = candidate?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if let first = name.first(where: { !$0.isWhitespace && !$0.isPunctuation && !$0.isSymbol }) {
                // One character even when upper-casing expands it ("ß" → "SS").
                return String(String(first).uppercased().prefix(1))
            }
        }
        return "?"
    }

    /// A character drawn as a colour emoji: a scalar with default emoji presentation, an emoji
    /// made explicit with VS16 (U+FE0F), a keycap (with U+20E3), a flag (two regional
    /// indicators) or a ZWJ / skin-tone sequence. A bare "❤" (text presentation), "1" + VS16
    /// without the keycap mark and a lone regional indicator draw as text, so they do not count.
    public static func isPictographic(_ character: Character) -> Bool {
        let scalars = Array(character.unicodeScalars)
        guard let first = scalars.first else { return false }
        func isRegionalIndicator(_ scalar: Unicode.Scalar) -> Bool { (0x1F1E6...0x1F1FF).contains(scalar.value) }
        if scalars.allSatisfy(isRegionalIndicator) { return scalars.count == 2 }
        if scalars.count == 1 { return first.properties.isEmojiPresentation }
        if scalars.last?.value == 0x20E3 { return "0123456789#*".unicodeScalars.contains(first) }
        guard !first.isASCII, first.properties.isEmoji else { return false }
        return scalars.contains {
            $0.properties.isEmojiPresentation || $0.value == 0xFE0F || $0.value == 0x200D || $0.properties.isEmojiModifier
        }
    }

    /// The server's `avatar_color` as "#RRGGBB", or nil when it is not a 6-digit hex colour
    /// (an invalid value would otherwise draw as black).
    public static func normalizedHexColor(_ raw: String?) -> String? {
        guard var hex = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !hex.isEmpty else { return nil }
        if hex.hasPrefix("#") { hex.removeFirst() }
        // ASCII only: `isHexDigit` also accepts full-width digits, which the colour parser cannot read.
        guard hex.count == 6, hex.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        return "#" + hex.uppercased()
    }

    /// Whether the initial reads better in black than in white on a fill of this WCAG relative
    /// luminance (picks the higher contrast ratio).
    public static func prefersDarkText(on luminance: Double) -> Bool {
        guard luminance.isFinite else { return false }
        let l = min(max(luminance, 0), 1)
        return (l + 0.05) / 0.05 > 1.05 / (l + 0.05)
    }
}
