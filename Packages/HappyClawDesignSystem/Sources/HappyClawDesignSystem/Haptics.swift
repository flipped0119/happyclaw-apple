import Foundation

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Unified tactile feedback entry point across iOS Taptic Engine and macOS Force Touch trackpad.
///
/// SwiftUI's `.sensoryFeedback(...)` can be dropped inside `List`/`Form`/`DisclosureGroup` or async
/// button actions. Calling pre-warmed native feedback performers directly on `@MainActor` guarantees
/// crisp, immediate physical feedback across interactive touchpoints while honoring `isEnabled`.
@MainActor
public enum HCHaptics {
    enum FeedbackEvent: Equatable, Sendable {
        case light
        case soft
        case medium
        case selection
        case success
        case warning
        case error
    }

    /// 应用层设置的全局设备触觉开关。
    public static var isEnabled: Bool = true

    #if DEBUG
    /// Debug-only test seam so `HappyClawDesignSystemTests` can verify preference gating deterministically
    /// without exposing mutable test hooks in Release builds or the public module API.
    static var feedbackSinkForTesting: (@MainActor (FeedbackEvent) -> Void)?
    #endif

    #if os(iOS)
    private static let lightGenerator = UIImpactFeedbackGenerator(style: .light)
    private static let softGenerator = UIImpactFeedbackGenerator(style: .soft)
    private static let mediumGenerator = UIImpactFeedbackGenerator(style: .medium)
    private static let selectionGenerator = UISelectionFeedbackGenerator()
    private static let notificationGenerator = UINotificationFeedbackGenerator()
    #endif

    /// Crisp subtle tap for navigation, tab switches, disclosures, and secondary buttons.
    public static func light() { emit(.light) }

    /// Cushioned tap for floating Liquid Glass controls and scroll-to-bottom.
    public static func soft() { emit(.soft) }

    /// Assertive physical tap for sending messages, pinning items, and attaching media.
    public static func medium() { emit(.medium) }

    /// Crisp detent tick for pickers, theme switches, segmented controls, and model selection.
    public static func selection() { emit(.selection) }

    /// Positive confirmation pattern (e.g. copied text, saved setting, upload finished).
    public static func success() { emit(.success) }

    /// Cautionary double-pulse (e.g. stopping an active run, destructive confirmation).
    public static func warning() { emit(.warning) }

    /// Error triple-pulse (e.g. send failed, network error).
    public static func error() { emit(.error) }

    private static func emit(_ event: FeedbackEvent) {
        guard isEnabled else { return }
        #if DEBUG
        if let sink = feedbackSinkForTesting {
            sink(event)
            return
        }
        #endif
        performSystemFeedback(event)
    }

    private static func performSystemFeedback(_ event: FeedbackEvent) {
        #if os(iOS)
        switch event {
        case .light:
            lightGenerator.prepare()
            lightGenerator.impactOccurred()
        case .soft:
            softGenerator.prepare()
            softGenerator.impactOccurred(intensity: 0.8)
        case .medium:
            mediumGenerator.prepare()
            mediumGenerator.impactOccurred()
        case .selection:
            selectionGenerator.prepare()
            selectionGenerator.selectionChanged()
        case .success:
            notificationGenerator.prepare()
            notificationGenerator.notificationOccurred(.success)
        case .warning:
            notificationGenerator.prepare()
            notificationGenerator.notificationOccurred(.warning)
        case .error:
            notificationGenerator.prepare()
            notificationGenerator.notificationOccurred(.error)
        }
        #elseif os(macOS)
        NSHapticFeedbackManager.defaultPerformer.perform(
            macFeedbackPattern(for: event),
            performanceTime: .default
        )
        #endif
    }

    #if os(macOS)
    static func macFeedbackPattern(
        for event: FeedbackEvent
    ) -> NSHapticFeedbackManager.FeedbackPattern {
        switch event {
        case .light, .soft, .selection:
            return .alignment
        case .medium, .warning, .error:
            return .levelChange
        case .success:
            return .generic
        }
    }
    #endif
}
