import SwiftUI
import HappyClawCore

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

    /// Fast micro-interaction short spring for tap confirmations, hover states, and badge swaps (M3).
    public static let quick: Animation = .spring(duration: 0.16, bounce: 0)

    /// Crisp press-compression springs for `HCTactileButtonStyle` icon and surface variants.
    public static let tactileIcon: Animation = .spring(duration: 0.15, bounce: 0)
    public static let tactilePress: Animation = .spring(duration: 0.19, bounce: 0)

    /// Critically damped double-tap zoom spring for media lightbox inspection.
    public static let zoom: Animation = .smooth(duration: 0.24, extraBounce: 0)

    /// High-frequency real-time audio meter tracking spring.
    public static let audioMeter: Animation = .spring(duration: 0.08, bounce: 0)

    /// Ambient continuous breathing cycles (disabled automatically when `accessibilityReduceMotion` is active).
    public static let ambientOrbPulse: Animation = .easeInOut(duration: 1.25)
    public static let ambientDotPulse: Animation = .easeInOut(duration: 1.10)

    /// Gentle fallback curve when `accessibilityReduceMotion` is enabled.
    public static let reduced: Animation = .easeInOut(duration: 0.14)

    // Composer (timings from nwverse/persona's input spec, MIT; itself measured from Telegram).
    /// Capsule ↔ card, moving with the keyboard: iOS 26's keyboard spring.
    public static let composerKeyboard: Animation = .interpolatingSpring(mass: 1, stiffness: 555.027, damping: 47.118)
    /// Send growing into the round button's place, and what it replaces leaving.
    public static let composerSwap: Animation = .smooth(duration: 0.4, extraBounce: 0)
    /// Round composer button: slow press, quick release. Springs, not bezier curves, so a release
    /// mid-press retargets with the current velocity instead of restarting (M4 interruptible).
    public static let composerPress: Animation = .smooth(duration: 0.4, extraBounce: 0)
    public static let composerRelease: Animation = .smooth(duration: 0.25, extraBounce: 0)

    /// Velocity-matched settle for a released drag (swipe-to-quote).
    public static func gestureSettle(initialVelocity: Double) -> Animation {
        .interpolatingSpring(duration: 0.28, bounce: 0.12, initialVelocity: initialVelocity)
    }

    /// Resolve an animation respecting `accessibilityReduceMotion`.
    public static func resolve(_ animation: Animation, reduceMotion: Bool) -> Animation {
        reduceMotion ? reduced : animation
    }

    /// Subtle upward insertion transition for newly sent messages (adapted from Hermex `ChatMotion`).
    public static func freshRowTransition(isUserRow: Bool, reduceMotion: Bool) -> AnyTransition {
        guard !reduceMotion else { return .identity }
        let insertion: AnyTransition = isUserRow ? .opacity.combined(with: .offset(y: 8)) : .opacity
        return .asymmetric(insertion: insertion, removal: .identity)
            .animation(freshRow)
    }

    /// Entrance timing for a fresh chat row.
    public static let freshRow: Animation = .smooth(duration: 0.22, extraBounce: 0)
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
    /// Skipped under Reduce Motion.
    func hcSymbolBounce<V: Equatable>(value: V) -> some View {
        modifier(HCSymbolBounceModifier(value: value))
    }

    /// Subtle GPU-dispatched pulse while an activity is running. Skipped under Reduce Motion
    /// and while the scene is not active.
    func hcSymbolPulse(isActive: Bool) -> some View {
        modifier(HCSymbolPulseModifier(isActive: isActive))
    }
}

private struct HCSymbolBounceModifier<V: Equatable>: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let value: V
    @State private var triggerCount = 0

    func body(content: Content) -> some View {
        content
            .symbolEffect(.bounce, value: triggerCount)
            .onChange(of: value) { _, _ in
                guard !reduceMotion else { return }
                triggerCount &+= 1
            }
    }
}

private struct HCSymbolPulseModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.hcScenePhase) private var scenePhase
    let isActive: Bool
    func body(content: Content) -> some View {
        content.symbolEffect(
            .pulse.wholeSymbol,
            isActive: HCAmbientAnimationGate.shouldAnimate(
                isActive: isActive, reduceMotion: reduceMotion, scenePhase: scenePhase
            )
        )
    }
}

/// Single rule for looping ambient animations (orbs, pulse dots, symbol pulses): they run only
/// while requested, the scene is active, and Reduce Motion is off. Background or inactive scenes
/// otherwise keep the render server busy for nothing.
public enum HCAmbientAnimationGate {
    public static func shouldAnimate(isActive: Bool, reduceMotion: Bool, scenePhase: HCScenePhase) -> Bool {
        isActive && !reduceMotion && scenePhase == .active
    }
}
