import Foundation

// Semantic design tokens layered on top of `HappyClawColorTokens`.
//
// Everything here is Foundation-only so it stays unit-testable without SwiftUI. The SwiftUI
// bridge (Font roles, scaled spacing, continuous shapes, glass roles) lives in
// `HappyClawDesignSystem/HCDesignTokensBridge.swift`.

// MARK: - Layers

/// Surface stacking order, from the page behind everything to floating content.
public enum HappyClawLayer: String, Sendable, CaseIterable {
    /// Page background.
    case base
    /// Cards, list rows and grouped sections sitting on the base.
    case raised
    /// Popovers, menus and sheets above raised content.
    case overlay
}

// MARK: - Run status

/// Visual status of a session or work item. Idle has no token on purpose: idle rows show no status.
public enum HappyClawRunStatus: String, Sendable, CaseIterable {
    case running
    case waiting
    case failed
    case done
}

public extension RGBColorToken {
    /// Same color with a different opacity.
    func withAlpha(_ alpha: Double) -> RGBColorToken {
        RGBColorToken(hex: hex, alpha: alpha)
    }

    /// Opaque result of drawing this (possibly translucent) color over an opaque background.
    func composited(over background: RGBColorToken) -> RGBColorToken {
        let a = min(max(alpha, 0), 1)
        func mix(_ top: Double, _ bottom: Double) -> Int {
            Int(((top * a + bottom * (1 - a)) * 255).rounded())
        }
        let r = mix(red, background.red)
        let g = mix(green, background.green)
        let b = mix(blue, background.blue)
        return RGBColorToken(hex: String(format: "#%02X%02X%02X", r, g, b))
    }
}

public extension HappyClawColorTokens {
    // MARK: Layers

    func layer(_ layer: HappyClawLayer) -> RGBColorToken {
        switch layer {
        case .base: return canvas
        case .raised: return groupedCard
        // Overlays rely on material and shadow for separation, so they share the raised color.
        case .overlay: return elevated
        }
    }

    // MARK: Status

    /// Foreground color of a status (dot, icon or short label).
    func status(_ status: HappyClawRunStatus) -> RGBColorToken {
        switch status {
        case .running: return accent
        case .waiting: return warning
        case .failed: return danger
        case .done: return success
        }
    }

    /// Tinted background behind a status label or badge.
    func statusSoft(_ status: HappyClawRunStatus) -> RGBColorToken {
        self.status(status).withAlpha(isDark ? 0.20 : 0.13)
    }

    // MARK: Tags

    /// Neutral chip background (workspace name, model, channel labels).
    var tagBackground: RGBColorToken { textMuted.withAlpha(isDark ? 0.18 : 0.12) }

    /// Text on `tagBackground`.
    var tagForeground: RGBColorToken { textSecondary }
}

// MARK: - Workspace colors

/// Eight fixed colors assigned to workspaces by a stable hash of their key, so a workspace keeps
/// its color across launches, devices and themes. The glyph on top is always white.
public enum HappyClawWorkspaceColor {
    public static let count = 8

    public static let light: [RGBColorToken] = [
        "#B4532A", "#2F6FB3", "#2E7D5B", "#7B4FBF",
        "#B23A6A", "#0E7C86", "#8A6A12", "#5B6472",
    ].map { RGBColorToken(hex: $0) }

    public static let dark: [RGBColorToken] = [
        "#C8643A", "#3D7FC4", "#2F8A63", "#8A5DCC",
        "#C2477A", "#13848F", "#97761A", "#667080",
    ].map { RGBColorToken(hex: $0) }

    public static let glyph = RGBColorToken(hex: "#FFFFFF")

    /// Stable index in `0..<count` (FNV-1a over UTF-8; Swift's `hashValue` is seeded per launch).
    public static func index(for key: String) -> Int {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return Int(hash % UInt64(count))
    }

    public static func color(for key: String, isDark: Bool) -> RGBColorToken {
        (isDark ? dark : light)[index(for: key)]
    }

    /// First visible character of a name, uppercased, for the workspace icon.
    public static func initial(of name: String) -> String {
        guard let first = name.trimmingCharacters(in: .whitespacesAndNewlines).first else { return "#" }
        return String(first).uppercased()
    }
}

// MARK: - Typography roles

/// Platform-neutral mirror of the Dynamic Type text styles the roles use.
public enum HappyClawTextStyle: String, Sendable, CaseIterable {
    case title3, headline, body, subheadline, footnote, caption, caption2

    /// Point size at the default (Large) content size category on iOS.
    public var basePointSize: Double {
        switch self {
        case .title3: return 20
        case .headline: return 17
        case .body: return 17
        case .subheadline: return 15
        case .footnote: return 13
        case .caption: return 12
        case .caption2: return 11
        }
    }
}

/// Text roles used across the app. Every role maps to a Dynamic Type text style so it scales
/// with the system setting; never use fixed point sizes for UI text (code blocks excepted).
public enum HappyClawTypeRole: String, Sendable, CaseIterable {
    /// Primary line of a row or card (session title).
    case title
    /// Reading text and form values.
    case body
    /// Secondary line of a row (summary, current action).
    case meta
    /// Section headers inside lists.
    case section
    /// Timestamps, counts, helper text.
    case caption
    /// Badges and the smallest labels.
    case micro

    public var textStyle: HappyClawTextStyle {
        switch self {
        case .title: return .headline
        case .body: return .body
        case .meta: return .subheadline
        case .section: return .footnote
        case .caption: return .caption
        case .micro: return .caption2
        }
    }

    public var defaultWeight: HappyClawFontWeight {
        switch self {
        case .title, .section: return .semibold
        case .body, .meta, .caption: return .regular
        case .micro: return .medium
        }
    }
}

public enum HappyClawFontWeight: String, Sendable, CaseIterable {
    case regular, medium, semibold, bold
}

// MARK: - Spacing & radius

/// 4-point spacing scale. Use the scaled variants in SwiftUI where spacing sits next to text.
public enum HappyClawSpacing: Double, Sendable, CaseIterable {
    case xs = 4
    case sm = 8
    case md = 12
    case lg = 16
    case xl = 24
}

/// Corner radii, always drawn with the continuous (squircle) style.
public enum HappyClawRadius: Double, Sendable, CaseIterable {
    case sm = 6
    case md = 10
    case lg = 14
    case xl = 20
}
