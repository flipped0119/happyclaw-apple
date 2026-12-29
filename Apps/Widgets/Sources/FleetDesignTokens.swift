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

    // Darken the same hues for small symbols and text on light backgrounds.
    static let needsYou = Tone(dotLight: 0x3774C1, dotDark: 0x5E9EF5, textLight: 0x285FA6, textDark: 0x5E9EF5)
    static let working = Tone(dotLight: 0xA16C29, dotDark: 0xD6A668, textLight: 0x85551F, textDark: 0xD6A668)
    static let done = Tone(dotLight: 0x41815F, dotDark: 0x6FB38E, textLight: 0x316C50, textDark: 0x6FB38E)
    static let failed = Tone(dotLight: 0xBB514C, dotDark: 0xDF7A74, textLight: 0xA03F3B, textDark: 0xDF7A74)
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
}

enum HCFleetSymbol {
    static let needsYou = "hand.raised.fill"
    static let working = "rays"
    static let failed = "exclamationmark.triangle.fill"
    static let done = "checkmark.circle.fill"
    static let idle = "sparkles"
    static let stale = "wifi.exclamationmark"
    static let locked = "lock.fill"

    static func symbol(for kind: HCFleetItemKind) -> String {
        switch kind {
        case .approval, .question, .blocked: return needsYou
        case .working: return working
        case .failed: return failed
        case .done: return done
        case .unknown: return idle
        }
    }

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
    static let limitedContent: CGFloat = 24
    static let minimalContent: CGFloat = 35
    static let compactContent: CGFloat = 94
    static let expandedTimerWidth: CGFloat = 60
    static let edge: CGFloat = 2
    static let face: CGFloat = 22
    static let expandedFace: CGFloat = 38
    static let column: CGFloat = 16
    static let gap: CGFloat = 8
    static let rowInset = column + gap
    static let ring: CGFloat = 1.5
    static let bar: CGFloat = 48
    static let barHeight: CGFloat = 4
    static let packedRowGap: CGFloat = 4
    static let rowsTop: CGFloat = 4
}

extension Color {
    init(hcHex hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}
