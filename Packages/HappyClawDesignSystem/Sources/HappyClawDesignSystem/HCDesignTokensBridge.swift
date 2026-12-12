import SwiftUI
import HappyClawDesignTokens

// SwiftUI bridge for the semantic tokens in `HappyClawSemanticTokens.swift`.
//
// Typography: use `.hcFont(.meta)` (follows Dynamic Type and the in-app text size) or
// `Font.hc(.meta)` where no view modifier fits (follows Dynamic Type only). Do not use
// `.font(.system(size:))` for UI text; `ci/check_engineering_guards.sh` rejects new uses.

// MARK: - Typography

public extension HappyClawTextStyle {
    var swiftUI: Font.TextStyle {
        switch self {
        case .title3: return .title3
        case .headline: return .headline
        case .body: return .body
        case .subheadline: return .subheadline
        case .footnote: return .footnote
        case .caption: return .caption
        case .caption2: return .caption2
        }
    }
}

public extension HappyClawFontWeight {
    var swiftUI: Font.Weight {
        switch self {
        case .regular: return .regular
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        }
    }
}

public extension Font {
    /// Font for a text role, scaled by Dynamic Type.
    ///
    /// macOS has no Dynamic Type and its text styles are smaller than iOS's (footnote is 10 pt), so
    /// there the role keeps the iOS default point size.
    static func hc(
        _ role: HappyClawTypeRole,
        weight: Font.Weight? = nil,
        design: Font.Design = .default
    ) -> Font {
        let resolvedWeight = weight ?? role.defaultWeight.swiftUI
        #if os(macOS)
        return .system(size: CGFloat(role.textStyle.basePointSize), weight: resolvedWeight, design: design) // hc-allow-fixed-font: macOS has no Dynamic Type
        #else
        return .system(role.textStyle.swiftUI, design: design, weight: resolvedWeight)
        #endif
    }
}

/// Applies a role font scaled by Dynamic Type and by the in-app text size setting.
private struct HCRoleFont: ViewModifier {
    @Environment(\.hcPalette) private var palette
    @ScaledMetric private var scaledSize: CGFloat
    let role: HappyClawTypeRole
    let weight: Font.Weight?
    let design: Font.Design

    init(role: HappyClawTypeRole, weight: Font.Weight?, design: Font.Design) {
        self.role = role
        self.weight = weight
        self.design = design
        let style = role.textStyle
        self._scaledSize = ScaledMetric(wrappedValue: CGFloat(style.basePointSize), relativeTo: style.swiftUI)
    }

    func body(content: Content) -> some View {
        content.font(font)
    }

    private var font: Font {
        let multiplier = palette.textSize.multiplier
        let resolvedWeight = weight ?? role.defaultWeight.swiftUI
        if multiplier == 1 {
            return .hc(role, weight: resolvedWeight, design: design)
        }
        // The in-app text size scales on top of Dynamic Type; `scaledSize` already follows it.
        return .system(size: scaledSize * CGFloat(multiplier), weight: resolvedWeight, design: design) // hc-allow-fixed-font: scaledSize follows Dynamic Type
    }
}

public extension View {
    /// Sets the font of a text role (Dynamic Type + in-app text size).
    func hcFont(
        _ role: HappyClawTypeRole,
        weight: Font.Weight? = nil,
        design: Font.Design = .default
    ) -> some View {
        modifier(HCRoleFont(role: role, weight: weight, design: design))
    }
}

// MARK: - Spacing

public extension HappyClawSpacing {
    var value: CGFloat { CGFloat(rawValue) }
}

/// Spacing that grows with Dynamic Type, for gaps that sit between lines of text.
///
///     @HCScaledSpacing(.sm) private var rowGap
@propertyWrapper
public struct HCScaledSpacing: DynamicProperty {
    @ScaledMetric private var scaled: CGFloat

    public init(_ spacing: HappyClawSpacing, relativeTo textStyle: Font.TextStyle = .body) {
        self._scaled = ScaledMetric(wrappedValue: spacing.value, relativeTo: textStyle)
    }

    public var wrappedValue: CGFloat { scaled }
}

// MARK: - Radius

public extension HappyClawRadius {
    var value: CGFloat { CGFloat(rawValue) }

    var shape: RoundedRectangle { RoundedRectangle(cornerRadius: value, style: .continuous) }
}

public extension View {
    /// Clips to a token radius with continuous corners.
    func hcClip(_ radius: HappyClawRadius) -> some View {
        clipShape(radius.shape)
    }
}

// MARK: - Glass

/// Material roles: `nav` for floating navigation chrome (interactive), `sheet` for panels.
public enum HCGlassRole: String, Sendable, CaseIterable {
    case nav
    case sheet

    var isInteractive: Bool { self == .nav }

    /// Material used where Liquid Glass is unavailable.
    public var fallbackMaterial: Material {
        switch self {
        case .nav: return .bar
        case .sheet: return .regularMaterial
        }
    }
}

public extension View {
    /// Applies a glass role (Liquid Glass on iOS 26+, themed fallback below or with reduced transparency).
    func hcGlass<S: Shape>(_ role: HCGlassRole, in shape: S) -> some View {
        modifier(HCLiquidGlassModifier(shape: shape, interactive: role.isInteractive, tinted: false))
    }

    /// Glass role on a token-radius rectangle.
    func hcGlass(_ role: HCGlassRole, radius: HappyClawRadius) -> some View {
        hcGlass(role, in: radius.shape)
    }
}

// MARK: - Palette accessors

public extension HappyClawPalette {
    func layer(_ layer: HappyClawLayer) -> Color { Color(token: tokens.layer(layer)) }

    func status(_ status: HappyClawRunStatus) -> Color { Color(token: tokens.status(status)) }

    func statusSoft(_ status: HappyClawRunStatus) -> Color { Color(token: tokens.statusSoft(status)) }

    var tagBackground: Color { Color(token: tokens.tagBackground) }

    var tagForeground: Color { Color(token: tokens.tagForeground) }

    func workspaceColor(for key: String) -> Color {
        Color(token: HappyClawWorkspaceColor.color(for: key, isDark: isDark))
    }

    var workspaceGlyph: Color { Color(token: HappyClawWorkspaceColor.glyph) }
}
