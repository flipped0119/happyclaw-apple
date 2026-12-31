import SwiftUI
import HappyClawCore
import HappyClawDesignTokens
#if canImport(UIKit)
import UIKit
#endif

public extension Color {
    init(token: RGBColorToken) {
        self.init(.sRGB, red: token.red, green: token.green, blue: token.blue, opacity: token.alpha)
    }
}

public extension HappyClawColorTokens {
    static func resolve(scheme: HappyClawColorScheme, isDark: Bool) -> HappyClawColorTokens {
        resolve(palette: HappyClawTokenPalette(rawValue: scheme.rawValue) ?? .orange, isDark: isDark)
    }
}

/// Applies the user's selected `HCTextSizeScale` and interface style at the `UIWindowScene` level
/// (inspired by Hermex `AppTextSize`).
///
/// Deliberately does not set `UIWindow.backgroundColor`: on iPad, a window painted that way comes
/// back from the background after a resize showing only that colour (#84). The theme canvas is
/// drawn by the root view instead; do not restore the window colour.
@MainActor
public enum HCSceneTextSizeApplier {
    public static func apply(_ scale: HCTextSizeScale) {
        #if os(iOS)
        let category: UIContentSizeCategory? = {
            switch scale {
            case .compact: return .medium
            case .standard: return nil
            case .comfortable: return .extraLarge
            case .large: return .extraExtraLarge
            case .extraLarge: return .extraExtraExtraLarge
            }
        }()
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            if let category {
                scene.traitOverrides.preferredContentSizeCategory = category
            } else {
                scene.traitOverrides.remove(UITraitPreferredContentSizeCategory.self)
            }
        }
        #endif
    }

    /// Applies the appearance mode to every window in the app's scenes. Leaves the window
    /// background untouched (see the type documentation, #84).
    public static func applyInterfaceStyle(mode: HappyClawAppearanceMode) {
        #if os(iOS)
        let style: UIUserInterfaceStyle = {
            switch mode {
            case .system: return .unspecified
            case .light: return .light
            case .dark: return .dark
            }
        }()
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows {
                if window.overrideUserInterfaceStyle != style {
                    window.overrideUserInterfaceStyle = style
                }
            }
        }
        #endif
    }
}

/// Resolved SwiftUI palette & theme personality injected into the view tree via `@Environment(\.hcPalette)`.
public struct HappyClawPalette: Sendable, Equatable {
    public let tokens: HappyClawColorTokens
    public let scheme: HappyClawColorScheme
    public let useAnthropicSerif: Bool
    public let fontFamily: HCFontFamily
    public let textSize: HCTextSizeScale
    public let wrapsCodeLines: Bool
    public let codeFontSize: Double
    public let systemTextScale: CGFloat
    public let brandAccentPreset: HCBrandAccentPreset
    public let assistantIconStyle: HCAssistantIconStyle
    public let reduceGlassEffects: Bool

    public init(
        scheme: HappyClawColorScheme,
        isDark: Bool,
        useAnthropicSerif: Bool,
        fontFamily: HCFontFamily? = nil,
        textSize: HCTextSizeScale = .standard,
        wrapsCodeLines: Bool = false,
        codeFontSize: Double = 13,
        brandAccentPreset: HCBrandAccentPreset = .themeDefault,
        assistantIconStyle: HCAssistantIconStyle = .classic,
        systemTextScale: CGFloat = 1,
        reduceGlassEffects: Bool = false
    ) {
        self.systemTextScale = systemTextScale
        self.scheme = scheme
        let resolved = HappyClawColorTokens.resolve(scheme: scheme, isDark: isDark)
        // Mac: neutral greys beside the system chrome; the theme keeps its accent.
        self.tokens = HCPlatform.isMac ? resolved.neutralizingSurfaces() : resolved
        self.useAnthropicSerif = useAnthropicSerif
        self.fontFamily = fontFamily ?? (useAnthropicSerif ? .serif : .system)
        self.textSize = textSize
        self.wrapsCodeLines = wrapsCodeLines
        self.codeFontSize = min(max(codeFontSize, AppearancePreferences.codeFontSizeRange.lowerBound), AppearancePreferences.codeFontSizeRange.upperBound)
        self.brandAccentPreset = brandAccentPreset
        self.assistantIconStyle = assistantIconStyle
        self.reduceGlassEffects = reduceGlassEffects
    }

    public var canvas: Color { Color(token: tokens.canvas) }
    public var surface: Color { Color(token: tokens.surface) }
    public var elevated: Color { Color(token: tokens.elevated) }
    public var groupedBackground: Color { Color(token: tokens.groupedBackground) }
    public var groupedCard: Color { Color(token: tokens.groupedCard) }
    public var codeBackground: Color { Color(token: tokens.codeBackground) }
    public var userBubble: Color { Color(token: tokens.userBubble) }
    public var accent: Color { Color(token: tokens.accent) }
    public var accentSoft: Color { Color(token: tokens.accentSoft) }
    public var textPrimary: Color { Color(token: tokens.textPrimary) }
    public var textSecondary: Color { Color(token: tokens.textSecondary) }
    public var textMuted: Color { Color(token: tokens.textMuted) }
    public var border: Color { Color(token: tokens.border) }
    public var success: Color { Color(token: tokens.success) }
    public var warning: Color { Color(token: tokens.warning) }
    public var danger: Color { Color(token: tokens.danger) }
    public var isDark: Bool { tokens.isDark }

    /// Theme-level geometry & border personality (beyond raw colors).
    public var cardCornerRadius: CGFloat { CGFloat(scheme.cardCornerRadius) }
    public var bubbleCornerRadius: CGFloat { CGFloat(scheme.bubbleCornerRadius) }
    public var borderOpacity: Double { scheme.borderOpacity }

    /// Brand halo/badge accent color (custom preset or active theme accent).
    public var brandAccent: Color {
        if let hex = brandAccentPreset.hex {
            return Color(token: RGBColorToken(hex: hex))
        }
        return accent
    }

    /// Foreground color used on top of solid `accent` fills (handles dark monochrome white accent).
    public var onAccent: Color {
        Color(token: tokens.onAccent)
    }

    /// Reading font for assistant prose supporting San Francisco, SF Rounded, Claude Serif,
    /// SF Mono, and 5-step Hermex-style reading size scaling.
    public func proseFont(size: CGFloat = 16) -> Font {
        // At the default in-app size, standard sizes use the native text style so prose follows
        // Dynamic Type exactly (same point size at Large). Other sizes keep the proportional path.
        if !HCPlatform.isMac, textSize.multiplier == 1, fontFamily != .mono,
           let style = Self.proseTextStyle(forSize: size) {
            return .system(style, design: proseDesign)
        }
        let scaled = size * textSize.multiplier * systemTextScale
        switch fontFamily {
        case .system:
            return useAnthropicSerif
                ? .system(size: scaled, weight: .regular, design: .serif) // hc-allow-fixed-font: scaled by systemTextScale and the in-app size
                : .system(size: scaled, weight: .regular, design: .default) // hc-allow-fixed-font: scaled by systemTextScale and the in-app size
        case .rounded:
            return .system(size: scaled, weight: .regular, design: .rounded) // hc-allow-fixed-font: scaled by systemTextScale and the in-app size
        case .serif:
            return .system(size: scaled, weight: .regular, design: .serif) // hc-allow-fixed-font: scaled by systemTextScale and the in-app size
        case .mono:
            return .system(size: max(12.5, scaled - 1), weight: .regular, design: .monospaced) // hc-allow-fixed-font: scaled by systemTextScale and the in-app size
        }
    }

    /// Text style whose default (Large) point size equals `size`, if any.
    static func proseTextStyle(forSize size: CGFloat) -> Font.TextStyle? {
        switch size {
        case 17: return .body
        case 16: return .callout
        case 15: return .subheadline
        case 13: return .footnote
        default: return nil
        }
    }

    private var proseDesign: Font.Design {
        switch fontFamily {
        case .system: return useAnthropicSerif ? .serif : .default
        case .rounded: return .rounded
        case .serif: return .serif
        case .mono: return .monospaced
        }
    }

    /// Dedicated monospaced font for code blocks and diffs obeying the user's `codeFontSize`.
    public var codeFont: Font {
        .system(size: CGFloat(codeFontSize) * textSize.multiplier * systemTextScale, weight: .regular, design: .monospaced) // hc-allow-fixed-font: scaled by systemTextScale and the in-app size
    }
}

extension EnvironmentValues {
    @Entry public var hcPalette = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false)
}

/// Applies the active HappyClaw theme (including separate Light/Dark palettes, scene-level
/// text sizing, code display settings, and brand accent) to a root view.
public struct HappyClawThemeContainer<Content: View>: View {
    @Environment(\.colorScheme) private var systemColorScheme
    let preferences: AppearancePreferences
    @ScaledMetric(relativeTo: .body) private var systemBodySize: CGFloat = 16
    @ViewBuilder let content: () -> Content

    public init(preferences: AppearancePreferences, @ViewBuilder content: @escaping () -> Content) {
        self.preferences = preferences
        self.content = content
    }

    private var effectiveIsDark: Bool {
        switch preferences.appearanceMode {
        case .system: return systemColorScheme == .dark
        case .light: return false
        case .dark: return true
        }
    }

    private var preferredScheme: ColorScheme? {
        switch preferences.appearanceMode {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    public var body: some View {
        let resolvedScheme = preferences.resolvedScheme(isDark: effectiveIsDark)
        let palette = HappyClawPalette(
            scheme: resolvedScheme,
            isDark: effectiveIsDark,
            useAnthropicSerif: preferences.useAnthropicSerif,
            fontFamily: preferences.fontFamily,
            textSize: preferences.textSize,
            wrapsCodeLines: preferences.wrapsCodeLines,
            codeFontSize: preferences.codeFontSize,
            brandAccentPreset: preferences.brandAccentPreset,
            assistantIconStyle: preferences.assistantIconStyle,
            systemTextScale: systemBodySize / 16,
            reduceGlassEffects: preferences.reduceGlassEffects
        )
        content()
            .environment(\.hcPalette, palette)
            .environment(\.colorScheme, effectiveIsDark ? .dark : .light)
            .tint(palette.accent)
            .preferredColorScheme(preferredScheme)
            .onAppear {
                HCSceneTextSizeApplier.apply(.standard)
                HCSceneTextSizeApplier.applyInterfaceStyle(mode: preferences.appearanceMode)
            }
            .onChange(of: preferences.appearanceMode) { _, nextMode in
                HCSceneTextSizeApplier.applyInterfaceStyle(mode: nextMode)
            }
            .onChange(of: effectiveIsDark) { _, _ in
                HCSceneTextSizeApplier.applyInterfaceStyle(mode: preferences.appearanceMode)
            }
    }
}

private struct HCScaledFont: ViewModifier {
    @Environment(\.hcPalette) private var palette
    @ScaledMetric(relativeTo: .caption) private var size: CGFloat = 12
    let weight: Font.Weight
    let design: Font.Design
    init(size: CGFloat, weight: Font.Weight, design: Font.Design) {
        self._size = ScaledMetric(wrappedValue: size, relativeTo: .caption)
        self.weight = weight
        self.design = design
    }
    func body(content: Content) -> some View {
        content.font(.system(size: size * palette.textSize.multiplier, weight: weight, design: design)) // hc-allow-fixed-font: legacy explicit-size API, scaled by the in-app size
    }
}

public extension View {
    func hcScaledFont(size: CGFloat, weight: Font.Weight = .regular, design: Font.Design = .default) -> some View {
        modifier(HCScaledFont(size: size, weight: weight, design: design))
    }
}
