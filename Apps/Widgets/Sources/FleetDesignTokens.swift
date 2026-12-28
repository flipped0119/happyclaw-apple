import Foundation
import HappyClawCore
import SwiftUI

// MARK: - High-Contrast Fleet Palette & Exact Island Metrics (RFC-0002 §3.4)

/// Fixed high-contrast status tones for Dynamic Island (pure OLED black) and Lock Screen / Home cards.
/// Self-contained in `HappyClawWidgets` so the extension never links `HappyClawDesignSystem`.
enum HCFleetPalette {
    struct Tone: Sendable {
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

    /// Needs user answer / approval / follow-up (bright electric blue).
    static let needsYou = Tone(dotLight: 0x007AFF, dotDark: 0x0A84FF, textLight: 0x0064C8, textDark: 0x409CFF)
    /// Active working sessions, background workers & running timers (warm amber).
    static let working = Tone(dotLight: 0xE8890C, dotDark: 0xFFB224, textLight: 0xA35A00, textDark: 0xFFB224)
    /// Recently completed sessions (crisp emerald green).
    static let done = Tone(dotLight: 0x30A46C, dotDark: 0x4CC38A, textLight: 0x1D7A4C, textDark: 0x4CC38A)
    /// Failed sessions / error runs (coral red).
    static let failed = Tone(dotLight: 0xD1342C, dotDark: 0xFF6961, textLight: 0xB3261E, textDark: 0xFF6961)
    /// Idle or unknown fallback tone.
    static let neutral = Tone(dotLight: 0x8E8E93, dotDark: 0xAEAEB2, textLight: 0x636366, textDark: 0xAEAEB2)

    static func track(onDark: Bool) -> Color {
        (onDark ? Color.white : Color.primary).opacity(0.4)
    }

    static func dot(for kind: HCFleetItemKind, onDark: Bool) -> Color {
        switch kind {
        case .question, .approval, .blocked: return needsYou.dot(onDark: onDark)
        case .working: return working.dot(onDark: onDark)
        case .failed: return failed.dot(onDark: onDark)
        case .done: return done.dot(onDark: onDark)
        case .unknown: return neutral.dot(onDark: onDark)
        }
    }

    static func text(for kind: HCFleetItemKind, onDark: Bool) -> Color {
        switch kind {
        case .question, .approval, .blocked: return needsYou.text(onDark: onDark)
        case .working: return working.text(onDark: onDark)
        case .failed: return failed.text(onDark: onDark)
        case .done: return done.text(onDark: onDark)
        case .unknown: return neutral.text(onDark: onDark)
        }
    }

    static func tint(for phase: HCFleetPhase, onDark: Bool) -> Color {
        switch phase {
        case .needsYou: return needsYou.dot(onDark: onDark)
        case .working: return working.dot(onDark: onDark)
        case .failed: return failed.dot(onDark: onDark)
        case .done: return done.dot(onDark: onDark)
        case .idle: return onDark ? Color.white.opacity(0.28) : neutral.dot(onDark: false)
        }
    }

    static func tint(for glyph: HCIslandGlyphLook, onDark: Bool) -> Color {
        switch glyph {
        case .attention: return needsYou.dot(onDark: onDark)
        case .failed: return failed.dot(onDark: onDark)
        case .working: return working.dot(onDark: onDark)
        case .done: return done.dot(onDark: onDark)
        case .idle: return onDark ? Color.white.opacity(0.45) : neutral.dot(onDark: false)
        }
    }

    /// Resolves the HappyClaw avatar primary accent color from `HCFleetAvatarLook`.
    static func brandAccent(for look: HCFleetAvatarLook?) -> Color {
        let accentKey = look?.accent.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let preset = HCBrandAccentPreset(rawValue: accentKey), let presetHex = preset.hex {
            return Color(hcHexString: presetHex)
        }
        if accentKey.hasPrefix("#"), let parsed = Color.hcParsedHex(accentKey) {
            return parsed
        }
        let scheme = look?.scheme.flatMap { HappyClawColorScheme(rawValue: $0) } ?? .orange
        return schemeAccent(scheme)
    }

    /// Resolves the HappyClaw avatar secondary highlight color from `HCFleetAvatarLook`.
    static func brandSecondary(for look: HCFleetAvatarLook?) -> Color {
        let accentKey = look?.accent.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let preset = HCBrandAccentPreset(rawValue: accentKey) {
            switch preset {
            case .amber: return Color(hcHex: 0xFBBF24)
            case .cobalt: return Color(hcHex: 0x60A5FA)
            case .violet: return Color(hcHex: 0xC084FC)
            case .coral: return Color(hcHex: 0xF87171)
            case .emerald: return Color(hcHex: 0x34D399)
            case .themeDefault: break
            }
        }
        if accentKey.hasPrefix("#"), let parsed = Color.hcParsedHex(accentKey) {
            return parsed.opacity(0.82)
        }
        let scheme = look?.scheme.flatMap { HappyClawColorScheme(rawValue: $0) } ?? .orange
        return schemeSecondary(scheme)
    }

    private static func schemeAccent(_ scheme: HappyClawColorScheme) -> Color {
        switch scheme {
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

    private static func schemeSecondary(_ scheme: HappyClawColorScheme) -> Color {
        switch scheme {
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

enum HCFleetSymbol {
    static let needsYou = "exclamationmark.bubble.fill"
    static let working = "gearshape.fill"
    static let failed = "exclamationmark.triangle.fill"
    static let done = "circle.fill"
    static let idle = "sparkles"
    static let timer = "timer"
    static let stale = "wifi.exclamationmark"
    static let locked = "lock.fill"

    static func symbol(for glyph: HCIslandGlyphLook) -> String {
        switch glyph {
        case .attention: return needsYou
        case .failed: return failed
        case .working: return working
        case .done: return done
        case .idle: return idle
        }
    }
}

/// Measured Dynamic Island layout geometry (RFC-0002 §3.4).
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
        .system(size: small ? smallNumber : number, weight: .bold, design: .rounded) // hc-allow-fixed-font: Dynamic Island fixed geometry
    }

    static func symbolFont(small: Bool = false) -> Font {
        .system(size: small ? smallSymbol : symbol, weight: .bold) // hc-allow-fixed-font: Dynamic Island fixed geometry
    }

    static func timerSymbolFont() -> Font {
        .system(size: timerSymbol, weight: .bold) // hc-allow-fixed-font: Dynamic Island fixed geometry
    }

    static func timerNumberFont() -> Font {
        .system(size: timerNumber, weight: .semibold).monospacedDigit() // hc-allow-fixed-font: Dynamic Island fixed geometry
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
        if let parsed = Color.hcParsedHex(hex, alpha: alpha) {
            self = parsed
        } else {
            self.init(hcHex: 0xDF7B54, alpha: alpha)
        }
    }

    static func hcParsedHex(_ raw: String, alpha: Double = 1.0) -> Color? {
        let cleaned = raw.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard cleaned.utf8.count == 6, let value = UInt32(cleaned, radix: 16) else {
            return nil
        }
        return Color(hcHex: value, alpha: alpha)
    }
}
