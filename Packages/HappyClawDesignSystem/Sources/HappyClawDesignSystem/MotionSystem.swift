import SwiftUI

/// Centralized iOS 26 / SwiftUI physics-based motion tokens and native transition modifiers.
///
/// Follows Apple HIG & iOS 26 best practices:
/// - Physics springs (`.spring(duration:bounce:)`) for interactive controls, morphing, and state changes.
/// - Graceful degradation to short opacity fades whenever `accessibilityReduceMotion` is enabled.
/// - Native Liquid Glass morphing via `.glassEffectID(_:in:)`, Hero Zoom via `.matchedTransitionSource` /
///   `.navigationTransition(.zoom)`, SF Symbols 7 `.symbolEffect` / `.replace`, and `.numericText()`.
public enum HCMotion {
    /// Crisp interactive spring for toggles, pills, pinning, and list reordering.
    public static let snappy: Animation = .smooth(duration: 0.22, extraBounce: 0)

    /// Restrained spring for Liquid Glass morphing, floating FAB appearance, and toast entries.
    public static let bouncy: Animation = .spring(duration: 0.30, bounce: 0.14)

    /// Critically damped smooth spring for panels, disclosures, and inspector transitions
    /// (aligned with Hermex `ChatMotion.disclosure`, zero overshoot).
    public static let smooth: Animation = .smooth(duration: 0.20, extraBounce: 0)

    /// Composer chrome & toolbar morphing curve (zero overshoot).
    public static let composerChrome: Animation = .smooth(duration: 0.22, extraBounce: 0)

    /// Fast micro-interaction feedback for tap confirmations and badge swaps.
    public static let quick: Animation = .easeInOut(duration: 0.16)

    /// Gentle fallback curve when `accessibilityReduceMotion` is enabled.
    public static let reduced: Animation = .easeInOut(duration: 0.14)

    /// Resolve an animation respecting `accessibilityReduceMotion`.
    public static func resolve(_ animation: Animation, reduceMotion: Bool) -> Animation {
        reduceMotion ? reduced : animation
    }

    /// Subtle upward insertion transition for newly sent messages (adapted from Hermex `ChatMotion`).
    public static func freshRowTransition(isUserRow: Bool, reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .identity }
        let insertion: AnyTransition = isUserRow ? .opacity.combined(with: .offset(y: 8)) : .opacity
        return .asymmetric(insertion: insertion, removal: .identity)
    }
}

public extension View {
    /// Attach an iOS 26 Liquid Glass morphing identifier inside an `HCGlassEffectGroup`.
    /// No-op on earlier SDKs or OS versions so callers stay concise and availability-clean.
    @ViewBuilder
    func hcGlassMorphID<ID: Hashable & Sendable>(_ id: ID, in namespace: Namespace.ID) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            self.glassEffectID(id, in: namespace)
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Mark a thumbnail or button as the zoom origin for a presented sheet or destination view.
    @ViewBuilder
    func hcMatchedZoomSource<ID: Hashable>(id: ID, in namespace: Namespace.ID) -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            self.matchedTransitionSource(id: id, in: namespace)
        } else {
            self
        }
    }

    /// Apply native zoom navigation/sheet transition matched to `hcMatchedZoomSource`.
    @ViewBuilder
    func hcZoomTransition<ID: Hashable>(sourceID: ID, in namespace: Namespace.ID) -> some View {
        #if os(iOS)
        if #available(iOS 18.0, *) {
            self.navigationTransition(.zoom(sourceID: sourceID, in: namespace))
        } else {
            self
        }
        #else
        self
        #endif
    }

    /// Animate in-place numeric counter changes with direction-aware digit rolling.
    func hcNumericTransition() -> some View {
        self.contentTransition(.numericText())
    }

    /// Animate SF Symbol swaps cleanly using the native `.replace` symbol effect.
    @ViewBuilder
    func hcSymbolReplace() -> some View {
        if #available(iOS 18.0, macOS 15.0, *) {
            self.contentTransition(.symbolEffect(.replace.downUp))
        } else {
            self.contentTransition(.symbolEffect(.replace))
        }
    }

    /// Trigger a single GPU-dispatched SF Symbol bounce when `value` changes.
    func hcSymbolBounce<V: Equatable>(value: V) -> some View {
        self.symbolEffect(.bounce, value: value)
    }

    /// Subtle GPU-dispatched pulse while an activity is running.
    func hcSymbolPulse(isActive: Bool) -> some View {
        self.symbolEffect(.pulse.wholeSymbol, isActive: isActive)
    }
}
