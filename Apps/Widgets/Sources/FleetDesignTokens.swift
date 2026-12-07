import SwiftUI
import HappyClawCore

// MARK: - High-Contrast Fleet Palette & Exact Island Metrics (Adapted from nwverse/persona, MIT)

/// Fixed high-contrast status tones for Dynamic Island (pure black) and Lock Screen cards.
/// Self-contained in the widget extension so `HappyClawWidgets` stays lightweight without linking `HappyClawDesignSystem`.
enum HCFleetPalette {
    struct Tone {
        let dotLight: UInt32
        let dotDark: UInt32
        let textLight: UInt32
        let textDark: UInt32

        func dot(onDark: Bool) -> Color {
            Color(hcHex: onDark ? dotDark : dotLight)
        }

        func text(onDark: Bool) -> Color {
            Color(hcHex: onDark ? textDark : textLight)
        }
    }

    /// Needs user answer / approval (Persona bright electric blue).
    static let needsYou = Tone(dotLight: 0x007AFF, dotDark: 0x0A84FF, textLight: 0x0064C8, textDark: 0x409CFF)
    /// Active working sessions & running timers (Persona warm amber).
    static let working = Tone(dotLight: 0xE8890C, dotDark: 0xFFB224, textLight: 0xA35A00, textDark: 0xFFB224)
    /// Recently completed unread sessions (Persona crisp emerald green).
    static let done = Tone(dotLight: 0x30A46C, dotDark: 0x4CC38A, textLight: 0x1D7A4C, textDark: 0x4CC38A)
    /// Failed sessions / error runs (Persona coral red).
    static let failed = Tone(dotLight: 0xD1342C, dotDark: 0xFF6961, textLight: 0xB3261E, textDark: 0xFF6961)

    static func track(onDark: Bool) -> Color {
        (onDark ? Color.white : Color.primary).opacity(0.4)
    }

    static func dot(for kind: HCFleetItemKind, onDark: Bool) -> Color {
        switch kind {
        case .question, .approval: return needsYou.dot(onDark: onDark)
        case .working: return working.dot(onDark: onDark)
        case .failed: return failed.dot(onDark: onDark)
        case .done: return done.dot(onDark: onDark)
        }
    }

    static func text(for kind: HCFleetItemKind, onDark: Bool) -> Color {
        switch kind {
        case .question, .approval: return needsYou.text(onDark: onDark)
        case .working: return working.text(onDark: onDark)
        case .failed: return failed.text(onDark: onDark)
        case .done: return done.text(onDark: onDark)
        }
    }

    static func tint(for phase: HCFleetPhase, onDark: Bool) -> Color {
        switch phase {
        case .needsYou: return needsYou.dot(onDark: onDark)
        case .working: return working.dot(onDark: onDark)
        case .failed: return failed.dot(onDark: onDark)
        case .done: return done.dot(onDark: onDark)
        case .none: return Color.white.opacity(0.28)
        }
    }

    /// Resolves the HappyClaw avatar primary accent color from the serialized appearance snapshot.
    static func brandAccent(for look: HCFleetAvatarLook) -> Color {
        if let presetHex = look.accentPreset.hex {
            return Color(hcHexString: presetHex)
        }
        switch look.colorScheme {
        case .orange: return Color(hcHex: 0xDF7B54)
        case .porcelain: return Color(hcHex: 0x3B82F6)
        case .sage: return Color(hcHex: 0x2FA974)
        case .teal: return Color(hcHex: 0x14B8A6)
        case .neutral: return Color(hcHex: 0x3F3F46)
        case .paper: return Color(hcHex: 0xC9883E)
        case .midnight: return Color(hcHex: 0x5B7CFA)
        case .ocean: return Color(hcHex: 0x269CD8)
        case .iris: return Color(hcHex: 0x8F6CE8)
        }
    }

    static func brandSecondary(for look: HCFleetAvatarLook) -> Color {
        switch look.accentPreset {
        case .amber: return Color(hcHex: 0xFBBF24)
        case .cobalt: return Color(hcHex: 0x60A5FA)
        case .violet: return Color(hcHex: 0xC084FC)
        case .coral: return Color(hcHex: 0xF87171)
        case .emerald: return Color(hcHex: 0x34D399)
        case .themeDefault:
            switch look.colorScheme {
            case .orange: return Color(hcHex: 0xF19A77)
            case .porcelain: return Color(hcHex: 0x60A5FA)
            case .sage: return Color(hcHex: 0x52D196)
            case .teal: return Color(hcHex: 0x2DD4BF)
            case .neutral: return Color(hcHex: 0x52525B)
            case .paper: return Color(hcHex: 0xE0A25E)
            case .midnight: return Color(hcHex: 0x8AA2FF)
            case .ocean: return Color(hcHex: 0x56B4E6)
            case .iris: return Color(hcHex: 0xA98BF5)
            }
        }
    }
}

enum HCFleetSymbol {
    static let needsYou = "exclamationmark.bubble.fill"
    static let working = "gearshape.fill"
    static let failed = "exclamationmark.triangle.fill"
    static let done = "circle.fill"
    static let timer = "timer"
    static let stale = "wifi.exclamationmark"
}

/// Measured Dynamic Island layout geometry adapted from Persona (`IslandMetrics.swift`).
enum HCIslandMetrics {
    static let limited: CGFloat = 28
    static let limitedContent: CGFloat = 24
    static let minimal: CGFloat = 45
    static let minimalContent: CGFloat = 35
    static let compactContent: CGFloat = 94

    static let symbol: CGFloat = 13
    static let number: CGFloat = 15
    static let smallSymbol: CGFloat = 10
    static let smallNumber: CGFloat = 12
    static let dot: CGFloat = 8
    static let smallDot: CGFloat = 6
    static let rowDot: CGFloat = 7
    static let timerSymbol: CGFloat = 11
    static let timerNumber: CGFloat = 13
    static let timerWidth: CGFloat = 40
    static let expandedTimerWidth: CGFloat = 60

    static let gap: CGFloat = 3
    static let smallGap: CGFloat = 1
    static let edge: CGFloat = 2

    static let face: CGFloat = 22
    static let faceGap: CGFloat = 4
    static let expandedFace: CGFloat = 26
    static let lockFace: CGFloat = 26

    static let ring: CGFloat = 1.5
    static let rowInset: CGFloat = 15
    static let bar: CGFloat = 48
    static let barHeight: CGFloat = 4
    static let rowGap: CGFloat = 8
    static let packedRowGap: CGFloat = 4
    static let rowsTop: CGFloat = 4

    static func numberFont(small: Bool = false) -> Font {
        .system(size: small ? smallNumber : number, weight: .bold, design: .rounded)
    }

    static func symbolFont(small: Bool = false) -> Font {
        .system(size: small ? smallSymbol : symbol, weight: .bold)
    }
}

extension Color {
    init(hcHex hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }

    init(hcHexString hex: String, alpha: Double = 1.0) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        self.init(hcHex: UInt32(truncatingIfNeeded: value), alpha: alpha)
    }
}
