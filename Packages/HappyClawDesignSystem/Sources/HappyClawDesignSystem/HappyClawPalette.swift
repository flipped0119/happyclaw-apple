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

/// Applies the user's selected `HCTextSizeScale`, window canvas background, and interface style
/// at the `UIWindowScene` level so lists, navigation bars, overscroll bounce, and keyboard transitions
/// stay cohesive and NEVER flash white in Dark Mode (inspired by Hermex `AppTextSize`).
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

    public static func applyWindowBackdrop(canvas: Color, mode: HappyClawAppearanceMode) {
        #if os(iOS)
        let uiColor = UIColor(canvas)
        let style: UIUserInterfaceStyle = {
            switch mode {
            case .system: return .unspecified
            case .light: return .light
            case .dark: return .dark
            }
        }()
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows {
                window.backgroundColor = uiColor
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
    public let brandAccentPreset: HCBrandAccentPreset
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
        reduceGlassEffects: Bool = false
    ) {
        self.scheme = scheme
        self.tokens = HappyClawColorTokens.resolve(scheme: scheme, isDark: isDark)
        self.useAnthropicSerif = useAnthropicSerif
        self.fontFamily = fontFamily ?? (useAnthropicSerif ? .serif : .system)
        self.textSize = textSize
        self.wrapsCodeLines = wrapsCodeLines
        self.codeFontSize = min(max(codeFontSize, AppearancePreferences.codeFontSizeRange.lowerBound), AppearancePreferences.codeFontSizeRange.upperBound)
        self.brandAccentPreset = brandAccentPreset
        self.reduceGlassEffects = reduceGlassEffects
    }

    public var canvas: Color { Color(token: tokens.canvas) }
    public var surface: Color { Color(token: tokens.surface) }
    public var elevated: Color { Color(token: tokens.elevated) }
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
        (scheme == .neutral && isDark) ? Color(token: RGBColorToken(hex: "#0C0C0E")) : .white
    }

    /// Reading font for assistant prose supporting San Francisco, SF Rounded, Claude Serif,
    /// SF Mono, and 5-step Hermex-style reading size scaling.
    public func proseFont(size: CGFloat = 16) -> Font {
        let scaled = size * textSize.multiplier
        switch fontFamily {
        case .system:
            return useAnthropicSerif
                ? .system(size: scaled, weight: .regular, design: .serif)
                : .system(size: scaled, weight: .regular, design: .default)
        case .rounded:
            return .system(size: scaled, weight: .regular, design: .rounded)
        case .serif:
            return .system(size: scaled, weight: .regular, design: .serif)
        case .mono:
            return .system(size: max(12.5, scaled - 1), weight: .regular, design: .monospaced)
        }
    }

    /// Dedicated monospaced font for code blocks and diffs obeying the user's `codeFontSize`.
    public var codeFont: Font {
        .system(size: CGFloat(codeFontSize), weight: .regular, design: .monospaced)
    }
}

private struct HappyClawPaletteKey: EnvironmentKey {
    static let defaultValue = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false)
}

public extension EnvironmentValues {
    var hcPalette: HappyClawPalette {
        get { self[HappyClawPaletteKey.self] }
        set { self[HappyClawPaletteKey.self] = newValue }
    }
}

/// Applies the active HappyClaw theme (including separate Light/Dark palettes, scene-level
/// text sizing, code display settings, and brand accent) to a root view.
public struct HappyClawThemeContainer<Content: View>: View {
    @Environment(\.colorScheme) private var systemColorScheme
    let preferences: AppearancePreferences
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
            reduceGlassEffects: preferences.reduceGlassEffects
        )
        content()
            .environment(\.hcPalette, palette)
            .tint(palette.accent)
            .preferredColorScheme(preferredScheme)
            .onAppear {
                HCSceneTextSizeApplier.apply(preferences.textSize)
                HCSceneTextSizeApplier.applyWindowBackdrop(canvas: palette.canvas, mode: preferences.appearanceMode)
            }
            .onChange(of: preferences.textSize) { _, next in
                HCSceneTextSizeApplier.apply(next)
            }
            .onChange(of: palette.tokens.canvas.hex) { _, _ in
                HCSceneTextSizeApplier.applyWindowBackdrop(canvas: palette.canvas, mode: preferences.appearanceMode)
            }
            .onChange(of: preferences.appearanceMode) { _, nextMode in
                HCSceneTextSizeApplier.applyWindowBackdrop(canvas: palette.canvas, mode: nextMode)
            }
    }
}
