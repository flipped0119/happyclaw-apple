import SwiftUI
import HappyClawDesignSystem

/// The composer's geometry (slim ChatGPT/Alma proportions): a 26pt-radius card,
/// 36pt round wells inside 44pt targets, and compact vertical insets so empty resting cards
/// stay around ~82–88pt while preserving full 44pt touch targets and smooth multi-line growth.
public enum HCComposerMetrics {
    public static let radius: CGFloat = 26
    public static let well: CGFloat = 36
    /// Where text, attachments and pasted blocks start inside the card.
    public static let contentInset: CGFloat = 16
    /// The toolbar row's horizontal inset.
    public static let rowInset: CGFloat = 6
    /// Slim bottom padding beneath the 44pt-hit-target toolbar row.
    public static let toolbarBottomInset: CGFloat = 2
    public static let capsuleInset: CGFloat = 4
    public static let capsuleVerticalInset: CGFloat = 2
    public static let capsuleFieldHeight: CGFloat = 46
}

/// Clear native Liquid Glass while floating over full-bleed messages; switches to a readable flat
/// surface with hairline when a docked software keyboard sits directly beneath it or under
/// Reduce Transparency. Keeps `.glassEffect` mounted via `.identity` so the text view preserves focus.
public struct HCComposerSurface: ViewModifier {
    public var flat: Bool
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(flat: Bool) {
        self.flat = flat
    }

    public nonisolated static func usesSolidBacking(
        flat: Bool,
        reduceTransparency: Bool,
        reduceGlassEffects: Bool
    ) -> Bool {
        flat || reduceTransparency || reduceGlassEffects
    }

    public static func flatHairlineStroke(isDark: Bool) -> Color {
        isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)
    }

    public func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: HCComposerMetrics.radius, style: .continuous)
        let solid = Self.usesSolidBacking(
            flat: flat,
            reduceTransparency: reduceTransparency,
            reduceGlassEffects: palette.reduceGlassEffects
        )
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
