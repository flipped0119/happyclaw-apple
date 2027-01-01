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

/// Semantic colors for each HappyClaw theme, with graphite surfaces in dark mode.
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
        // Calibrated to luminous near-neutral alabaster / graphite surfaces so iOS 26/27 native
        // Liquid Glass sidebars, toolbars, and scroll edge blurs blend seamlessly without warm/cool
        // seams while keeping the signature warm terracotta `#C96442` accent.
        case (.orange, false):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#FCFCFB"),
                surface: RGBColorToken(hex: "#F4F4F5"),
                elevated: RGBColorToken(hex: "#FFFFFF"),
                codeBackground: RGBColorToken(hex: "#F3F4F6"),
                userBubble: RGBColorToken(hex: "#F3F2F0"),
                accent: RGBColorToken(hex: "#C96442"),
                accentSoft: RGBColorToken(hex: "#C96442", alpha: 0.13),
                textPrimary: RGBColorToken(hex: "#141416"),
                textSecondary: RGBColorToken(hex: "#4A4B50"),
                textMuted: RGBColorToken(hex: "#686970"),
                border: RGBColorToken(hex: "#E6E6E8"),
                success: RGBColorToken(hex: "#2E7D5B"),
                warning: RGBColorToken(hex: "#B45309"),
                danger: RGBColorToken(hex: "#C53B3B"),
                isDark: false
            )
        case (.orange, true):
            return HappyClawColorTokens(
                canvas: RGBColorToken(hex: "#19191B"),
                surface: RGBColorToken(hex: "#222225"),
                elevated: RGBColorToken(hex: "#2A2A2E"),
                codeBackground: RGBColorToken(hex: "#151517"),
                userBubble: RGBColorToken(hex: "#2F2927"),
                accent: RGBColorToken(hex: "#D97E58"),
                accentSoft: RGBColorToken(hex: "#D97E58", alpha: 0.15),
                textPrimary: RGBColorToken(hex: "#EBEBEF"),
                textSecondary: RGBColorToken(hex: "#BABAC2"),
                textMuted: RGBColorToken(hex: "#9999A3"),
                border: RGBColorToken(hex: "#343439"),
                success: RGBColorToken(hex: "#7BA791"),
                warning: RGBColorToken(hex: "#CBA887"),
                danger: RGBColorToken(hex: "#CD8C86"),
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
                canvas: RGBColorToken(hex: "#16181D"),
                surface: RGBColorToken(hex: "#1E2128"),
                elevated: RGBColorToken(hex: "#262A33"),
                codeBackground: RGBColorToken(hex: "#121419"),
                userBubble: RGBColorToken(hex: "#293447"),
                accent: RGBColorToken(hex: "#78A5E8"),
                accentSoft: RGBColorToken(hex: "#78A5E8", alpha: 0.15),
                textPrimary: RGBColorToken(hex: "#E7E9EE"),
                textSecondary: RGBColorToken(hex: "#B5BBC6"),
                textMuted: RGBColorToken(hex: "#959DAB"),
                border: RGBColorToken(hex: "#323640"),
                success: RGBColorToken(hex: "#7BA791"),
                warning: RGBColorToken(hex: "#CBA887"),
                danger: RGBColorToken(hex: "#CD8C86"),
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
                canvas: RGBColorToken(hex: "#171A18"),
                surface: RGBColorToken(hex: "#1F2220"),
                elevated: RGBColorToken(hex: "#272B28"),
                codeBackground: RGBColorToken(hex: "#131614"),
                userBubble: RGBColorToken(hex: "#26372F"),
                accent: RGBColorToken(hex: "#6EBE94"),
                accentSoft: RGBColorToken(hex: "#6EBE94", alpha: 0.15),
                textPrimary: RGBColorToken(hex: "#E7EBE8"),
                textSecondary: RGBColorToken(hex: "#B5BEB9"),
                textMuted: RGBColorToken(hex: "#949F99"),
                border: RGBColorToken(hex: "#323834"),
                success: RGBColorToken(hex: "#7BA791"),
                warning: RGBColorToken(hex: "#CBA887"),
                danger: RGBColorToken(hex: "#CD8C86"),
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
                canvas: RGBColorToken(hex: "#161919"),
                surface: RGBColorToken(hex: "#1E2122"),
                elevated: RGBColorToken(hex: "#26292A"),
                codeBackground: RGBColorToken(hex: "#121515"),
                userBubble: RGBColorToken(hex: "#233736"),
                accent: RGBColorToken(hex: "#5CBFB3"),
                accentSoft: RGBColorToken(hex: "#5CBFB3", alpha: 0.15),
                textPrimary: RGBColorToken(hex: "#E6EAEA"),
                textSecondary: RGBColorToken(hex: "#B3BEBE"),
                textMuted: RGBColorToken(hex: "#929E9E"),
                border: RGBColorToken(hex: "#303637"),
                success: RGBColorToken(hex: "#7BA791"),
                warning: RGBColorToken(hex: "#CBA887"),
                danger: RGBColorToken(hex: "#CD8C86"),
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
                canvas: RGBColorToken(hex: "#16161A"),
                surface: RGBColorToken(hex: "#1E1E23"),
                elevated: RGBColorToken(hex: "#26262C"),
                codeBackground: RGBColorToken(hex: "#121216"),
                userBubble: RGBColorToken(hex: "#303036"),
                accent: RGBColorToken(hex: "#C8CAD0"),
                accentSoft: RGBColorToken(hex: "#C8CAD0", alpha: 0.12),
                textPrimary: RGBColorToken(hex: "#E6E6EA"),
                textSecondary: RGBColorToken(hex: "#B6B6BE"),
                textMuted: RGBColorToken(hex: "#9898A1"),
                border: RGBColorToken(hex: "#333339"),
                success: RGBColorToken(hex: "#7BA791"),
                warning: RGBColorToken(hex: "#CBA887"),
                danger: RGBColorToken(hex: "#CD8C86"),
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
                canvas: RGBColorToken(hex: "#1B1A18"),
                surface: RGBColorToken(hex: "#23221F"),
                elevated: RGBColorToken(hex: "#2B2A26"),
                codeBackground: RGBColorToken(hex: "#171614"),
                userBubble: RGBColorToken(hex: "#373026"),
                accent: RGBColorToken(hex: "#D5A168"),
                accentSoft: RGBColorToken(hex: "#D5A168", alpha: 0.15),
                textPrimary: RGBColorToken(hex: "#EDEAE6"),
                textSecondary: RGBColorToken(hex: "#BFBAB2"),
                textMuted: RGBColorToken(hex: "#A19B90"),
                border: RGBColorToken(hex: "#36342F"),
                success: RGBColorToken(hex: "#7BA791"),
                warning: RGBColorToken(hex: "#CBA887"),
                danger: RGBColorToken(hex: "#CD8C86"),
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
                canvas: RGBColorToken(hex: "#16171C"),
                surface: RGBColorToken(hex: "#1E1F25"),
                elevated: RGBColorToken(hex: "#26272E"),
                codeBackground: RGBColorToken(hex: "#121318"),
                userBubble: RGBColorToken(hex: "#2B3044"),
                accent: RGBColorToken(hex: "#8399E8"),
                accentSoft: RGBColorToken(hex: "#8399E8", alpha: 0.15),
                textPrimary: RGBColorToken(hex: "#E6E7ED"),
                textSecondary: RGBColorToken(hex: "#B6B8C5"),
                textMuted: RGBColorToken(hex: "#979BAD"),
                border: RGBColorToken(hex: "#32333C"),
                success: RGBColorToken(hex: "#7BA791"),
                warning: RGBColorToken(hex: "#CBA887"),
                danger: RGBColorToken(hex: "#CD8C86"),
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
                canvas: RGBColorToken(hex: "#16191C"),
                surface: RGBColorToken(hex: "#1E2125"),
                elevated: RGBColorToken(hex: "#262A2E"),
                codeBackground: RGBColorToken(hex: "#121518"),
                userBubble: RGBColorToken(hex: "#243443"),
                accent: RGBColorToken(hex: "#6BB0D6"),
                accentSoft: RGBColorToken(hex: "#6BB0D6", alpha: 0.15),
                textPrimary: RGBColorToken(hex: "#E6E9EC"),
                textSecondary: RGBColorToken(hex: "#B4BCC3"),
                textMuted: RGBColorToken(hex: "#939EAA"),
                border: RGBColorToken(hex: "#30363B"),
                success: RGBColorToken(hex: "#7BA791"),
                warning: RGBColorToken(hex: "#CBA887"),
                danger: RGBColorToken(hex: "#CD8C86"),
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
                canvas: RGBColorToken(hex: "#19181C"),
                surface: RGBColorToken(hex: "#211F25"),
                elevated: RGBColorToken(hex: "#29272E"),
                codeBackground: RGBColorToken(hex: "#151418"),
                userBubble: RGBColorToken(hex: "#342E41"),
                accent: RGBColorToken(hex: "#A994DE"),
                accentSoft: RGBColorToken(hex: "#A994DE", alpha: 0.15),
                textPrimary: RGBColorToken(hex: "#EAE8ED"),
                textSecondary: RGBColorToken(hex: "#BCB7C4"),
                textMuted: RGBColorToken(hex: "#9F99AA"),
                border: RGBColorToken(hex: "#36333B"),
                success: RGBColorToken(hex: "#7BA791"),
                warning: RGBColorToken(hex: "#CBA887"),
                danger: RGBColorToken(hex: "#CD8C86"),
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
