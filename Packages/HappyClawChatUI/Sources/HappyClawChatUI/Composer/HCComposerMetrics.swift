import SwiftUI
import HappyClawDesignSystem

/// The composer's geometry, after persona's shell composer (numbers only): a 32pt-radius card,
/// 36pt round wells inside 44pt targets, and an 8pt inset row so the send circle sits concentric
/// with the corner.
public enum HCComposerMetrics {
    public static let radius: CGFloat = 32
    public static let well: CGFloat = 38
    /// Where text, attachments and pasted blocks start inside the card.
    public static let contentInset: CGFloat = 18
    /// The toolbar row's inset: puts the + glyph's left edge on `contentInset` (44pt target, ~23pt glyph).
    public static let rowInset: CGFloat = 7
    public static let capsuleInset: CGFloat = 4
    public static let capsuleVerticalInset: CGFloat = 2
    public static let capsuleFieldHeight: CGFloat = 48
}

/// Glass while floating; a flat fill and hairline while `flat`. The glass is switched to
/// `.identity` rather than removed so the text view inside keeps its identity and focus.
public struct HCComposerSurface: ViewModifier {
    public var flat: Bool
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(flat: Bool) {
        self.flat = flat
    }

    public static func flatHairlineStroke(isDark: Bool) -> Color {
        isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)
    }

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: HCComposerMetrics.radius, style: .continuous)
        let solid = flat || reduceTransparency || palette.reduceGlassEffects
        let glassy = content
            .background { shape.fill(palette.elevated).opacity(solid ? 1 : 0) }
            .overlay {
                shape
                    .strokeBorder(Self.flatHairlineStroke(isDark: palette.isDark), lineWidth: 0.5)
                    .opacity(solid ? 1 : 0)
            }
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            glassy.glassEffect(solid ? .identity : .regular, in: shape)
        } else {
            glassy.background { shape.fill(.ultraThinMaterial).opacity(solid ? 0 : 1) }
        }
        #else
        glassy.background { shape.fill(.ultraThinMaterial).opacity(solid ? 0 : 1) }
        #endif
    }
}

/// Expands a 32pt composer control to the 44pt minimum hit target without growing its visual footprint.
public enum HCComposerHitTarget {
    public static let visual: CGFloat = 32
    public static let minimum: CGFloat = 44
    public static var outset: CGFloat { (minimum - visual) / 2 }
}
