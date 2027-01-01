import SwiftUI
import HappyClawDesignTokens

/// Deterministic resolution rules for native Apple button styles so unit tests can verify
/// Liquid Glass adoption, Reduce Transparency fallback, and chip selection semantics without UIKit.
public enum HCNativeButtonPolicy {
    public enum GlassResolution: Equatable, Sendable {
        case nativeGlass
        case nativeGlassProminent
        case fallbackBordered
        case fallbackBorderedProminent
    }

    public enum ChipResolution: Equatable, Sendable {
        case borderedProminent
        case bordered
    }

    public static func resolveGlass(
        prominent: Bool,
        reduceTransparency: Bool,
        reduceGlassEffects: Bool,
        supportsLiquidGlass: Bool
    ) -> GlassResolution {
        let opaque = HCLiquidGlassModifier<Capsule>.shouldUseOpaqueFallback(
            reduceTransparency: reduceTransparency,
            reduceGlassEffects: reduceGlassEffects
        )
        if supportsLiquidGlass && !opaque {
            return prominent ? .nativeGlassProminent : .nativeGlass
        }
        return prominent ? .fallbackBorderedProminent : .fallbackBordered
    }

    public static func resolveChip(selected: Bool) -> ChipResolution {
        selected ? .borderedProminent : .bordered
    }
}

/// Applies Apple's native iOS 26 / macOS 26 `.buttonStyle(.glass)` / `.buttonStyle(.glassProminent)`
/// directly to a `Button` or `Menu`, with automatic `.bordered` / `.borderedProminent` fallback
/// under Reduce Transparency, reduced-glass palettes, or pre-26 OS versions.
///
/// Implemented as a `ViewModifier` rather than a custom `ButtonStyle` so `.buttonStyle(.glass)`
/// never recurses through `Button(configuration)`.
public struct HCNativeGlassButtonModifier: ViewModifier {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    let prominent: Bool
    let tint: Color?
    let shape: ButtonBorderShape

    public init(
        prominent: Bool = false,
        tint: Color? = nil,
        shape: ButtonBorderShape = .capsule
    ) {
        self.prominent = prominent
        self.tint = tint
        self.shape = shape
    }

    private var usesOpaqueFallback: Bool {
        HCLiquidGlassModifier<Capsule>.shouldUseOpaqueFallback(
            reduceTransparency: reduceTransparency,
            reduceGlassEffects: palette.reduceGlassEffects
        )
    }

    public func body(content: Content) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            if usesOpaqueFallback {
                fallbackButton(content)
            } else if prominent {
                applyingTint(
                    content
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(shape),
                    fallbackNeutral: false
                )
            } else {
                applyingTint(
                    content
                        .buttonStyle(.glass)
                        .buttonBorderShape(shape),
                    fallbackNeutral: false
                )
            }
        } else {
            fallbackButton(content)
        }
        #else
        fallbackButton(content)
        #endif
    }

    @ViewBuilder
    private func fallbackButton(_ content: Content) -> some View {
        if prominent {
            applyingTint(
                content
                    .buttonStyle(.borderedProminent)
                    .buttonBorderShape(shape),
                fallbackNeutral: false
            )
        } else {
            applyingTint(
                content
                    .buttonStyle(.bordered)
                    .buttonBorderShape(shape),
                fallbackNeutral: true
            )
        }
    }

    @ViewBuilder
    private func applyingTint<V: View>(_ view: V, fallbackNeutral: Bool) -> some View {
        if let tint {
            view.tint(tint)
        } else if fallbackNeutral {
            view.tint(palette.textSecondary)
        } else {
            view
        }
    }
}

/// Applies Apple's native capsule chip button style (`.borderedProminent` when selected,
/// neutral `.bordered` when unselected) at `.controlSize(.small)`.
public struct HCNativeChipButtonModifier: ViewModifier {
    @Environment(\.hcPalette) private var palette

    let selected: Bool
    let tint: Color?

    public init(selected: Bool, tint: Color? = nil) {
        self.selected = selected
        self.tint = tint
    }

    public func body(content: Content) -> some View {
        if selected {
            content
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .tint(tint ?? palette.accent)
        } else {
            content
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .tint(tint ?? palette.textSecondary)
        }
    }
}

public extension View {
    /// Styles a `Button` or `Menu` with native iOS 26 / macOS 26 Liquid Glass (`.glass` or
    /// `.glassProminent`) and `.buttonBorderShape(shape)`, automatically falling back to native
    /// `.bordered` / `.borderedProminent` when Reduce Transparency or reduced-glass mode is active.
    func hcNativeGlassButtonStyle(
        prominent: Bool = false,
        tint: Color? = nil,
        shape: ButtonBorderShape = .capsule
    ) -> some View {
        modifier(HCNativeGlassButtonModifier(prominent: prominent, tint: tint, shape: shape))
    }

    /// Styles a filter chip, compact scope pill, or inline capsule toggle with native
    /// `.borderedProminent` (selected) / `.bordered` (unselected) + `.buttonBorderShape(.capsule)`
    /// + `.controlSize(.small)`.
    func hcNativeChipButtonStyle(
        selected: Bool,
        tint: Color? = nil
    ) -> some View {
        modifier(HCNativeChipButtonModifier(selected: selected, tint: tint))
    }
}
