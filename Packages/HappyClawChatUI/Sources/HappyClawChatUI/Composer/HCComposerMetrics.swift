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
    /// Single-row field height matching the 44pt minimum touch target (`44 + 2×2 = 48pt` total pill height).
    public static let capsuleFieldHeight: CGFloat = 44
    /// Total resting height of the single-row floating glass capsule (`48pt`).
    public static var capsuleRestingHeight: CGFloat {
        capsuleFieldHeight + 2 * capsuleVerticalInset
    }
    /// Gap between a detached 32pt queued-follow-ups strip and the 48pt capsule below it (FLP-506).
    public static let queuedTrayCapsuleSpacing: CGFloat = 6
    /// Continuous corner radius for the detached queued-follow-ups glass strip (`16pt` = true pill at 32pt).
    public static let detachedQueuedTrayRadius: CGFloat = 16
    /// Bottom padding above a docked software keyboard or flush bottom window edge (aligned with Alma).
    public static let keyboardDockBottomPadding: CGFloat = 8
    /// Bottom padding when floating over a Home Indicator safe area (aligned with Alma: `bottomGap = 0`).
    public static let homeIndicatorDockBottomPadding: CGFloat = 0
    /// Bottom padding for the macOS desktop composer dock.
    public static let macDockBottomPadding: CGFloat = 8

    /// Derives the container's bottom safe-area height (e.g. Home Indicator) by comparing the
    /// safe-area-bounded dock's `maxY` against a sibling backing view expanded via
    /// `.ignoresSafeArea(.container, edges: .bottom)` in the same coordinate space (FLP-506).
    public static func resolvedBottomSafeAreaInset(
        dockMaxY: CGFloat,
        extendedBottomMaxY: CGFloat
    ) -> CGFloat {
        guard dockMaxY.isFinite, extendedBottomMaxY.isFinite else { return 0 }
        return max(0, extendedBottomMaxY - dockMaxY)
    }

    /// Resolves the composer dock's bottom padding (FLP-506, aligned with Alma `ChatView`):
    /// - macOS desktop: `8pt` bottom breathing room.
    /// - Docked software keyboard: `8pt` clearance above the keyboard.
    /// - Floating over a Home Indicator safe area (`bottomSafeAreaInset > 0.5`): `0pt` so the 48pt
    ///   translucent glass capsule sits flush at the top of the Home Indicator safe area.
    /// - Floating without a bottom safe area (Home-button iPhone / floating window): `8pt`.
    public static func dockBottomPadding(
        isMac: Bool,
        isSoftwareKeyboardVisible: Bool,
        bottomSafeAreaInset: CGFloat
    ) -> CGFloat {
        if isMac { return macDockBottomPadding }
        if isSoftwareKeyboardVisible { return keyboardDockBottomPadding }
        let hasBottomSafeArea = bottomSafeAreaInset.isFinite && bottomSafeAreaInset > 0.5
        return hasBottomSafeArea ? homeIndicatorDockBottomPadding : keyboardDockBottomPadding
    }
}

/// Clear native Liquid Glass while floating over full-bleed messages; switches to a readable flat
/// surface with hairline when a docked software keyboard sits directly beneath it or under
/// Reduce Transparency. Keeps `.glassEffect` mounted via `.identity` so the text view preserves focus.
public struct HCComposerSurface: ViewModifier {
    public var flat: Bool
    public var cornerRadius: CGFloat
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    public init(flat: Bool, cornerRadius: CGFloat = HCComposerMetrics.radius) {
        self.flat = flat
        self.cornerRadius = cornerRadius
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
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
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
