#if canImport(UIKit)
import SwiftUI
import UIKit

/// UIKit fonts matching `proseFont(size:)`, for text drawn with TextKit instead of SwiftUI `Text`
/// (`HCNativeProseView`). Same rules: at the default in-app size a standard size follows Dynamic
/// Type through its text style; other sizes scale proportionally.
public extension HappyClawPalette {
    /// The UIKit counterpart of `proseFont(size:)`, optionally with a heavier weight.
    func proseUIFont(size: CGFloat = 16, weight: UIFont.Weight = .regular, traits: UITraitCollection? = nil) -> UIFont {
        let design = proseUIDesign
        if !HCPlatform.isMac, textSize.multiplier == 1, fontFamily != .mono,
           let style = Self.proseTextStyle(forSize: size).flatMap(Self.uiTextStyle) {
            return Self.styled(UIFont.preferredFont(forTextStyle: style, compatibleWith: traits), weight: weight, design: design)
        }
        var scaled = size * textSize.multiplier * systemTextScale
        if fontFamily == .mono { scaled = max(12.5, scaled - 1) }
        return Self.styled(UIFont.systemFont(ofSize: scaled, weight: weight), weight: weight, design: design) // hc-allow-fixed-font: scaled by systemTextScale and the in-app size
    }

    /// A Dynamic Type text style font (headings), in the prose design, with `weight`.
    func proseUIFont(style: UIFont.TextStyle, weight: UIFont.Weight, traits: UITraitCollection? = nil) -> UIFont {
        Self.styled(UIFont.preferredFont(forTextStyle: style, compatibleWith: traits), weight: weight, design: proseUIDesign)
    }

    /// The UIKit counterpart of `codeFont`. `systemTextScale` is the app-wide Dynamic Type scale; a
    /// view whose Dynamic Type size differs (an override) scales by its own size instead.
    func codeUIFont(dynamicTypeSize: DynamicTypeSize? = nil) -> UIFont {
        var scale = systemTextScale
        if let dynamicTypeSize {
            let body = UIFont.preferredFont(forTextStyle: .body, compatibleWith: UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize)))
            let standard = UIFont.preferredFont(forTextStyle: .body, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large))
            scale = body.pointSize / standard.pointSize
        }
        return UIFont.monospacedSystemFont(ofSize: CGFloat(codeFontSize) * textSize.multiplier * scale, weight: .regular) // hc-allow-fixed-font: scaled by the Dynamic Type size and the in-app size
    }

    /// Monospaced font for inline `code` next to prose of `font`.
    static func inlineCodeUIFont(matching font: UIFont) -> UIFont {
        UIFont.monospacedSystemFont(ofSize: font.pointSize, weight: .regular) // hc-allow-fixed-font: derived from the prose font's scaled size
    }

    private var proseUIDesign: UIFontDescriptor.SystemDesign {
        switch fontFamily {
        case .system: return useAnthropicSerif ? .serif : .default
        case .rounded: return .rounded
        case .serif: return .serif
        case .mono: return .monospaced
        }
    }

    private static func uiTextStyle(_ style: Font.TextStyle) -> UIFont.TextStyle? {
        switch style {
        case .body: return .body
        case .callout: return .callout
        case .subheadline: return .subheadline
        case .footnote: return .footnote
        default: return nil
        }
    }

    private static func styled(_ font: UIFont, weight: UIFont.Weight, design: UIFontDescriptor.SystemDesign) -> UIFont {
        var descriptor = font.fontDescriptor
        if weight != .regular {
            descriptor = descriptor.addingAttributes([.traits: [UIFontDescriptor.TraitKey.weight: weight]])
        }
        if design != .default, let withDesign = descriptor.withDesign(design) {
            descriptor = withDesign
        }
        // Contextual half-width CJK punctuation ("chws"), as SwiftUI `Text` sets it.
        descriptor = descriptor.addingAttributes([.featureSettings: [[
            UIFontDescriptor.FeatureKey(rawValue: "CTFeatureOpenTypeTag"): "chws",
            UIFontDescriptor.FeatureKey(rawValue: "CTFeatureOpenTypeValue"): 1,
        ]]])
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }
}
#endif
