import SwiftUI
import HappyClawCore
import HappyClawDesignTokens

public extension Color {
    init(token: RGBColorToken) {
        self.init(.sRGB, red: token.red, green: token.green, blue: token.blue, opacity: token.alpha)
    }
}

/// Resolved SwiftUI palette injected into the view tree via `@Environment(\.hcPalette)`.
public struct HappyClawPalette: Sendable, Equatable {
    public let tokens: HappyClawColorTokens
    public let scheme: HappyClawColorScheme
    public let useAnthropicSerif: Bool
    public let fontFamily: HCFontFamily
    public let textSize: HCTextSizeScale

    public init(
        scheme: HappyClawColorScheme,
        isDark: Bool,
        useAnthropicSerif: Bool,
        fontFamily: HCFontFamily? = nil,
        textSize: HCTextSizeScale = .standard
    ) {
        self.scheme = scheme
        self.tokens = HappyClawColorTokens.resolve(scheme: scheme, isDark: isDark)
        self.useAnthropicSerif = useAnthropicSerif
        self.fontFamily = fontFamily ?? (useAnthropicSerif ? .serif : .system)
        self.textSize = textSize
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

/// Applies the active HappyClaw palette & optional color scheme override to a root view.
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
        let palette = HappyClawPalette(
            scheme: preferences.colorScheme,
            isDark: effectiveIsDark,
            useAnthropicSerif: preferences.useAnthropicSerif,
            fontFamily: preferences.fontFamily,
            textSize: preferences.textSize
        )
        content()
            .environment(\.hcPalette, palette)
            .tint(palette.accent)
            .preferredColorScheme(preferredScheme)
    }
}
