import Foundation

/// Pure token-layer palette identifiers, kept independent of `HappyClawCore` so
/// extensions and standalone token consumers never pull in business packages.
public enum HappyClawTokenPalette: String, Codable, Sendable, CaseIterable, Identifiable {
    case orange
    case porcelain
    case sage
    case teal
    case neutral
    case paper
    case midnight
    case ocean
    case iris

    public var id: String { rawValue }
}

/// Platform-independent RGB color token (0.0...1.0) so tokens remain 100% unit-testable.
public struct RGBColorToken: Sendable, Equatable {
    public let red: Double
    public let green: Double
    public let blue: Double
    public let alpha: Double
    public let hex: String

    public init(hex: String, alpha: Double = 1.0) {
        self.hex = hex
        self.alpha = alpha
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        self.red = Double((value >> 16) & 0xFF) / 255.0
        self.green = Double((value >> 8) & 0xFF) / 255.0
        self.blue = Double(value & 0xFF) / 255.0
    }

    /// WCAG 2.1 relative luminance for automated contrast verification in tests.
    public var relativeLuminance: Double {
        func linearize(_ c: Double) -> Double {
            c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(red) + 0.7152 * linearize(green) + 0.0722 * linearize(blue)
    }

    /// Grey with the same Rec. 709 luma of the gamma-encoded components (close to, not exactly, equal relative
    /// luminance for saturated colours; the surfaces it is used on are near-grey already). Alpha kept.
    public var neutralGray: RGBColorToken {
        let luma = 0.2126 * red + 0.7152 * green + 0.0722 * blue
        let level = Int((min(max(luma, 0), 1) * 255).rounded())
        let pair = String(format: "%02X", level)
        return RGBColorToken(hex: "#\(pair)\(pair)\(pair)", alpha: alpha)
    }

    public func contrastRatio(with other: RGBColorToken) -> Double {
        let l1 = max(relativeLuminance, other.relativeLuminance)
        let l2 = min(relativeLuminance, other.relativeLuminance)
        return (l1 + 0.05) / (l2 + 0.05)
    }
}

/// Complete semantic color palette synchronized 1:1 with HappyClaw Web `globals.css`.
public struct HappyClawColorTokens: Sendable, Equatable {
    public let canvas: RGBColorToken
    public let surface: RGBColorToken
    public let elevated: RGBColorToken
    public let codeBackground: RGBColorToken
    public let userBubble: RGBColorToken
    public let accent: RGBColorToken
    /// Legible foreground for every accent, including bright dark-mode accents.
    public var onAccent: RGBColorToken {
        let white = RGBColorToken(hex: "#FFFFFF")
        let black = RGBColorToken(hex: "#0C0C0E")
        return white.contrastRatio(with: accent) >= black.contrastRatio(with: accent) ? white : black
    }
    public let accentSoft: RGBColorToken
    public let textPrimary: RGBColorToken
    public let textSecondary: RGBColorToken
    public let textMuted: RGBColorToken
    public let border: RGBColorToken
    public let success: RGBColorToken
    public let warning: RGBColorToken
    public let danger: RGBColorToken
    public let isDark: Bool

    /// Page color behind grouped (inset card) lists. Dark: the deepest canvas. Light: `surface`
    /// when it is tinted (differs from `elevated`), otherwise `canvas`, so white cards always stand out.
    public var groupedBackground: RGBColorToken {
        if isDark { return canvas }
        return surface == elevated ? canvas : surface
    }

    /// Card color of grouped (inset card) lists, one step above `groupedBackground`.
    public var groupedCard: RGBColorToken { elevated }

    /// The same palette with backgrounds, borders and text turned to neutral grey of equal lightness;
    /// accent and status colours unchanged. The Mac uses it so windows sit with the system's neutral
    /// menus, popovers and sidebar material instead of a warm-tinted grey (themes stay distinct
    /// through their accent).
    public func neutralizingSurfaces() -> HappyClawColorTokens {
        HappyClawColorTokens(
            canvas: canvas.neutralGray, surface: surface.neutralGray, elevated: elevated.neutralGray,
            codeBackground: codeBackground.neutralGray, userBubble: userBubble.neutralGray,
            accent: accent, accentSoft: accentSoft,
            textPrimary: textPrimary.neutralGray, textSecondary: textSecondary.neutralGray,
            textMuted: textMuted.neutralGray, border: border.neutralGray,
            success: success, warning: warning, danger: danger, isDark: isDark
        )
    }

    public static func resolve(schemeID: String, isDark: Bool) -> HappyClawColorTokens {
        resolve(palette: HappyClawTokenPalette(rawValue: schemeID) ?? .orange, isDark: isDark)
    }

    public static func resolve(palette: HappyClawTokenPalette, isDark: Bool) -> HappyClawColorTokens {
        switch (palette, isDark) {
        // MARK: Default — Claude Warm Terracotta (HappyClaw Official Default)
        case (.orange, false):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#FAF9F5"),
                surface: RGBColorToken(hex: "#F0EEE6"),
                elevated: RGBColorToken(hex: "#FDFCFA"),
                codeBackground: RGBColorToken(hex: "#EDEAE0"),
                userBubble: RGBColorToken(hex: "#EFECE3"),
                accent: RGBColorToken(hex: "#C96442"),
                accentSoft: RGBColorToken(hex: "#C96442", alpha: 0.13),
                textPrimary: RGBColorToken(hex: "#141413"),
                textSecondary: RGBColorToken(hex: "#4B4843"),
                textMuted: RGBColorToken(hex: "#6E6962"),
                border: RGBColorToken(hex: "#E1DFD8"),
                success: RGBColorToken(hex: "#2E7D5B"),
                warning: RGBColorToken(hex: "#B45309"),
                danger: RGBColorToken(hex: "#C53B3B"),
                isDark: false
            )
        case (.orange, true):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#1A1917"),
                surface: RGBColorToken(hex: "#252320"),
                elevated: RGBColorToken(hex: "#2E2B27"),
                codeBackground: RGBColorToken(hex: "#141311"),
                userBubble: RGBColorToken(hex: "#322E2A"),
                accent: RGBColorToken(hex: "#DF7B54"),
                accentSoft: RGBColorToken(hex: "#DF7B54", alpha: 0.18),
                textPrimary: RGBColorToken(hex: "#F6F4EE"),
                textSecondary: RGBColorToken(hex: "#CFCAC0"),
                textMuted: RGBColorToken(hex: "#9B958C"),
                border: RGBColorToken(hex: "#3A3631"),
                success: RGBColorToken(hex: "#4ADE80"),
                warning: RGBColorToken(hex: "#FBBF24"),
                danger: RGBColorToken(hex: "#F87171"),
                isDark: true
            )

        // MARK: Flagship — Porcelain Minimal (Linear / Things 3 Crisp Light & Obsidian Dark)
        case (.porcelain, false):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#F6F7F9"),
                surface: RGBColorToken(hex: "#FFFFFF"),
                elevated: RGBColorToken(hex: "#FFFFFF"),
                codeBackground: RGBColorToken(hex: "#F0F2F6"),
                userBubble: RGBColorToken(hex: "#EBF1FF"),
                accent: RGBColorToken(hex: "#2563EB"),
                accentSoft: RGBColorToken(hex: "#2563EB", alpha: 0.10),
                textPrimary: RGBColorToken(hex: "#0F172A"),
                textSecondary: RGBColorToken(hex: "#475569"),
                textMuted: RGBColorToken(hex: "#5B6678"),
                border: RGBColorToken(hex: "#E5E8EF"),
                success: RGBColorToken(hex: "#15803D"),
                warning: RGBColorToken(hex: "#B45309"),
                danger: RGBColorToken(hex: "#DC2626"),
                isDark: false
            )
        case (.porcelain, true):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#0B0D12"),
                surface: RGBColorToken(hex: "#13161F"),
                elevated: RGBColorToken(hex: "#1B1F2B"),
                codeBackground: RGBColorToken(hex: "#080A0E"),
                userBubble: RGBColorToken(hex: "#1B2A4A"),
                accent: RGBColorToken(hex: "#60A5FA"),
                accentSoft: RGBColorToken(hex: "#60A5FA", alpha: 0.16),
                textPrimary: RGBColorToken(hex: "#F1F5F9"),
                textSecondary: RGBColorToken(hex: "#B8C4D6"),
                textMuted: RGBColorToken(hex: "#7E8CA3"),
                border: RGBColorToken(hex: "#232838"),
                success: RGBColorToken(hex: "#4ADE80"),
                warning: RGBColorToken(hex: "#FBBF24"),
                danger: RGBColorToken(hex: "#F87171"),
                isDark: true
            )

        // MARK: Flagship — Scandinavian Sage & Deep Pine
        case (.sage, false):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#F4F7F5"),
                surface: RGBColorToken(hex: "#FFFFFF"),
                elevated: RGBColorToken(hex: "#FFFFFF"),
                codeBackground: RGBColorToken(hex: "#EBF1ED"),
                userBubble: RGBColorToken(hex: "#E5F2EB"),
                accent: RGBColorToken(hex: "#1B7A56"),
                accentSoft: RGBColorToken(hex: "#1B7A56", alpha: 0.11),
                textPrimary: RGBColorToken(hex: "#14221C"),
                textSecondary: RGBColorToken(hex: "#43594F"),
                textMuted: RGBColorToken(hex: "#53675D"),
                border: RGBColorToken(hex: "#DDE6E0"),
                success: RGBColorToken(hex: "#15803D"),
                warning: RGBColorToken(hex: "#B45309"),
                danger: RGBColorToken(hex: "#C53B3B"),
                isDark: false
            )
        case (.sage, true):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#0C1411"),
                surface: RGBColorToken(hex: "#13201B"),
                elevated: RGBColorToken(hex: "#1B2B25"),
                codeBackground: RGBColorToken(hex: "#080E0C"),
                userBubble: RGBColorToken(hex: "#183328"),
                accent: RGBColorToken(hex: "#52D196"),
                accentSoft: RGBColorToken(hex: "#52D196", alpha: 0.16),
                textPrimary: RGBColorToken(hex: "#ECF5F0"),
                textSecondary: RGBColorToken(hex: "#B6CCC0"),
                textMuted: RGBColorToken(hex: "#849E90"),
                border: RGBColorToken(hex: "#23372F"),
                success: RGBColorToken(hex: "#52D196"),
                warning: RGBColorToken(hex: "#FBBF24"),
                danger: RGBColorToken(hex: "#F87171"),
                isDark: true
            )

        // MARK: Classic — HappyClaw Teal (Refined Crisp White Surface)
        case (.teal, false):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#F5F9FA"),
                surface: RGBColorToken(hex: "#FFFFFF"),
                elevated: RGBColorToken(hex: "#FFFFFF"),
                codeBackground: RGBColorToken(hex: "#ECF3F5"),
                userBubble: RGBColorToken(hex: "#E3F4F1"),
                accent: RGBColorToken(hex: "#0D9488"),
                accentSoft: RGBColorToken(hex: "#0D9488", alpha: 0.11),
                textPrimary: RGBColorToken(hex: "#0F172A"),
                textSecondary: RGBColorToken(hex: "#334155"),
                textMuted: RGBColorToken(hex: "#59687D"),
                border: RGBColorToken(hex: "#DCE4EC"),
                success: RGBColorToken(hex: "#0F9D58"),
                warning: RGBColorToken(hex: "#D97706"),
                danger: RGBColorToken(hex: "#DC2626"),
                isDark: false
            )
        case (.teal, true):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#0F172A"),
                surface: RGBColorToken(hex: "#172236"),
                elevated: RGBColorToken(hex: "#1E293B"),
                codeBackground: RGBColorToken(hex: "#0A1120"),
                userBubble: RGBColorToken(hex: "#16333B"),
                accent: RGBColorToken(hex: "#2DD4BF"),
                accentSoft: RGBColorToken(hex: "#2DD4BF", alpha: 0.16),
                textPrimary: RGBColorToken(hex: "#F8FAFC"),
                textSecondary: RGBColorToken(hex: "#CBD5E1"),
                textMuted: RGBColorToken(hex: "#94A3B8"),
                border: RGBColorToken(hex: "#2B3A52"),
                success: RGBColorToken(hex: "#34D399"),
                warning: RGBColorToken(hex: "#FBBF24"),
                danger: RGBColorToken(hex: "#F87171"),
                isDark: true
            )

        // MARK: Minimal — Monochrome Neutral
        case (.neutral, false):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#FAFAFA"),
                surface: RGBColorToken(hex: "#F2F2F4"),
                elevated: RGBColorToken(hex: "#FFFFFF"),
                codeBackground: RGBColorToken(hex: "#EBEBEF"),
                userBubble: RGBColorToken(hex: "#ECECEE"),
                accent: RGBColorToken(hex: "#18181B"),
                accentSoft: RGBColorToken(hex: "#18181B", alpha: 0.09),
                textPrimary: RGBColorToken(hex: "#111113"),
                textSecondary: RGBColorToken(hex: "#3F3F46"),
                textMuted: RGBColorToken(hex: "#686871"),
                border: RGBColorToken(hex: "#E4E4E7"),
                success: RGBColorToken(hex: "#16A34A"),
                warning: RGBColorToken(hex: "#CA8A04"),
                danger: RGBColorToken(hex: "#DC2626"),
                isDark: false
            )
        case (.neutral, true):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#000000"),
                surface: RGBColorToken(hex: "#111114"),
                elevated: RGBColorToken(hex: "#1A1A1F"),
                codeBackground: RGBColorToken(hex: "#0A0A0D"),
                userBubble: RGBColorToken(hex: "#202026"),
                accent: RGBColorToken(hex: "#F4F4F5"),
                accentSoft: RGBColorToken(hex: "#F4F4F5", alpha: 0.14),
                textPrimary: RGBColorToken(hex: "#FAFAFA"),
                textSecondary: RGBColorToken(hex: "#D4D4D8"),
                textMuted: RGBColorToken(hex: "#A1A1AA"),
                border: RGBColorToken(hex: "#2C2C33"),
                success: RGBColorToken(hex: "#4ADE80"),
                warning: RGBColorToken(hex: "#FACC15"),
                danger: RGBColorToken(hex: "#F87171"),
                isDark: true
            )

        // MARK: Hermex-Inspired — Warm Paper (Refined Clean Ivory Surface)
        case (.paper, false):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#F7F3EB"),
                surface: RGBColorToken(hex: "#FFFDF9"),
                elevated: RGBColorToken(hex: "#FFFFFF"),
                codeBackground: RGBColorToken(hex: "#EFE9DC"),
                userBubble: RGBColorToken(hex: "#EFE7D8"),
                accent: RGBColorToken(hex: "#9A5B13"),
                accentSoft: RGBColorToken(hex: "#9A5B13", alpha: 0.11),
                textPrimary: RGBColorToken(hex: "#26211C"),
                textSecondary: RGBColorToken(hex: "#584F45"),
                textMuted: RGBColorToken(hex: "#70665C"),
                border: RGBColorToken(hex: "#E2DACB"),
                success: RGBColorToken(hex: "#2A7349"),
                warning: RGBColorToken(hex: "#A66314"),
                danger: RGBColorToken(hex: "#B83C38"),
                isDark: false
            )
        case (.paper, true):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#1F1E1C"),
                surface: RGBColorToken(hex: "#2A2926"),
                elevated: RGBColorToken(hex: "#33312D"),
                codeBackground: RGBColorToken(hex: "#171614"),
                userBubble: RGBColorToken(hex: "#35322C"),
                accent: RGBColorToken(hex: "#E0A25E"),
                accentSoft: RGBColorToken(hex: "#E0A25E", alpha: 0.18),
                textPrimary: RGBColorToken(hex: "#F1EEE8"),
                textSecondary: RGBColorToken(hex: "#C7C2B8"),
                textMuted: RGBColorToken(hex: "#9B968C"),
                border: RGBColorToken(hex: "#3C3933"),
                success: RGBColorToken(hex: "#58C98A"),
                warning: RGBColorToken(hex: "#F4BE71"),
                danger: RGBColorToken(hex: "#F87171"),
                isDark: true
            )

        // MARK: Hermex-Inspired — Midnight Indigo (Refined Crisp Card Surface)
        case (.midnight, false):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#F4F6FB"),
                surface: RGBColorToken(hex: "#FFFFFF"),
                elevated: RGBColorToken(hex: "#FFFFFF"),
                codeBackground: RGBColorToken(hex: "#E9EEF8"),
                userBubble: RGBColorToken(hex: "#E6ECFC"),
                accent: RGBColorToken(hex: "#3558E8"),
                accentSoft: RGBColorToken(hex: "#3558E8", alpha: 0.11),
                textPrimary: RGBColorToken(hex: "#12172A"),
                textSecondary: RGBColorToken(hex: "#414B69"),
                textMuted: RGBColorToken(hex: "#5E6884"),
                border: RGBColorToken(hex: "#D9DFEE"),
                success: RGBColorToken(hex: "#18794E"),
                warning: RGBColorToken(hex: "#B45309"),
                danger: RGBColorToken(hex: "#DC2626"),
                isDark: false
            )
        case (.midnight, true):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#080B1F"),
                surface: RGBColorToken(hex: "#121734"),
                elevated: RGBColorToken(hex: "#1A2044"),
                codeBackground: RGBColorToken(hex: "#050716"),
                userBubble: RGBColorToken(hex: "#1B2452"),
                accent: RGBColorToken(hex: "#6E8BFF"),
                accentSoft: RGBColorToken(hex: "#6E8BFF", alpha: 0.18),
                textPrimary: RGBColorToken(hex: "#EEF0FA"),
                textSecondary: RGBColorToken(hex: "#BAC0DC"),
                textMuted: RGBColorToken(hex: "#8F95B5"),
                border: RGBColorToken(hex: "#23294E"),
                success: RGBColorToken(hex: "#4ADE80"),
                warning: RGBColorToken(hex: "#FBBF24"),
                danger: RGBColorToken(hex: "#F87171"),
                isDark: true
            )

        // MARK: Hermex-Inspired — Ocean Blue (Refined Clean Surface)
        case (.ocean, false):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#F3F8FB"),
                surface: RGBColorToken(hex: "#FFFFFF"),
                elevated: RGBColorToken(hex: "#FFFFFF"),
                codeBackground: RGBColorToken(hex: "#E6F1F6"),
                userBubble: RGBColorToken(hex: "#E2F1F8"),
                accent: RGBColorToken(hex: "#0F6A9C"),
                accentSoft: RGBColorToken(hex: "#0F6A9C", alpha: 0.11),
                textPrimary: RGBColorToken(hex: "#11262F"),
                textSecondary: RGBColorToken(hex: "#39525E"),
                textMuted: RGBColorToken(hex: "#546C78"),
                border: RGBColorToken(hex: "#D0E2EA"),
                success: RGBColorToken(hex: "#16794B"),
                warning: RGBColorToken(hex: "#B45309"),
                danger: RGBColorToken(hex: "#C53B3B"),
                isDark: false
            )
        case (.ocean, true):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#08141B"),
                surface: RGBColorToken(hex: "#102029"),
                elevated: RGBColorToken(hex: "#162B36"),
                codeBackground: RGBColorToken(hex: "#050E13"),
                userBubble: RGBColorToken(hex: "#14303F"),
                accent: RGBColorToken(hex: "#56B4E6"),
                accentSoft: RGBColorToken(hex: "#56B4E6", alpha: 0.18),
                textPrimary: RGBColorToken(hex: "#E6F2F7"),
                textSecondary: RGBColorToken(hex: "#B1C8D3"),
                textMuted: RGBColorToken(hex: "#86A0AD"),
                border: RGBColorToken(hex: "#1E3440"),
                success: RGBColorToken(hex: "#4ADE80"),
                warning: RGBColorToken(hex: "#FBBF24"),
                danger: RGBColorToken(hex: "#F87171"),
                isDark: true
            )

        // MARK: Hermex-Inspired — Dusk Iris (Refined Crisp Silk Surface)
        case (.iris, false):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#F7F5FC"),
                surface: RGBColorToken(hex: "#FFFFFF"),
                elevated: RGBColorToken(hex: "#FFFFFF"),
                codeBackground: RGBColorToken(hex: "#EFEAF8"),
                userBubble: RGBColorToken(hex: "#ECE4FA"),
                accent: RGBColorToken(hex: "#6D3FC8"),
                accentSoft: RGBColorToken(hex: "#6D3FC8", alpha: 0.11),
                textPrimary: RGBColorToken(hex: "#211A33"),
                textSecondary: RGBColorToken(hex: "#4D4366"),
                textMuted: RGBColorToken(hex: "#6C6285"),
                border: RGBColorToken(hex: "#E0D8EF"),
                success: RGBColorToken(hex: "#1F7A4C"),
                warning: RGBColorToken(hex: "#B45309"),
                danger: RGBColorToken(hex: "#C53B3B"),
                isDark: false
            )
        case (.iris, true):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#100C1C"),
                surface: RGBColorToken(hex: "#1C162C"),
                elevated: RGBColorToken(hex: "#261F3B"),
                codeBackground: RGBColorToken(hex: "#0A0714"),
                userBubble: RGBColorToken(hex: "#292044"),
                accent: RGBColorToken(hex: "#A98BF5"),
                accentSoft: RGBColorToken(hex: "#A98BF5", alpha: 0.18),
                textPrimary: RGBColorToken(hex: "#EFEAF8"),
                textSecondary: RGBColorToken(hex: "#C2B9D8"),
                textMuted: RGBColorToken(hex: "#9C92B5"),
                border: RGBColorToken(hex: "#302849"),
                success: RGBColorToken(hex: "#4ADE80"),
                warning: RGBColorToken(hex: "#FBBF24"),
                danger: RGBColorToken(hex: "#F87171"),
                isDark: true
            )
        }
    }
}

/// Shared layout & Liquid Glass spacing scale.
public enum HappyClawMetrics {
    public static let cornerSmall: Double = 12
    public static let cornerMedium: Double = 18
    public static let cornerLarge: Double = 24
    public static let cornerPill: Double = 999
    public static let pagePadding: Double = 16
    public static let cardPadding: Double = 14
    public static let sectionSpacing: Double = 18
}
