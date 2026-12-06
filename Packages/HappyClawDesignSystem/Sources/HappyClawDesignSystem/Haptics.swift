import Foundation

#if os(iOS)
import UIKit
#endif

/// Reliable, zero-latency native iOS Taptic Engine feedback manager modeled after Hermex (`SessionHaptics`).
///
/// SwiftUI's `.sensoryFeedback(...)` can be dropped inside `List`/`Form`/`DisclosureGroup` or async
/// button actions. Calling pre-warmed UIKit feedback generators directly on `@MainActor` guarantees
/// crisp, immediate physical feedback across every interactive touchpoint on real iPhones.
@MainActor
public enum HCHaptics {
    /// Global user preference; mirrored from `AppStore.hapticsEnabled`.
    public static var isEnabled: Bool = true

    #if os(iOS)
    private static let lightGenerator = UIImpactFeedbackGenerator(style: .light)
    private static let softGenerator = UIImpactFeedbackGenerator(style: .soft)
    private static let mediumGenerator = UIImpactFeedbackGenerator(style: .medium)
    private static let selectionGenerator = UISelectionFeedbackGenerator()
    private static let notificationGenerator = UINotificationFeedbackGenerator()
    #endif

    /// Crisp subtle tap for navigation, tab switches, disclosures, and secondary buttons.
    public static func light() {
        guard isEnabled else { return }
        #if os(iOS)
        lightGenerator.prepare()
        lightGenerator.impactOccurred()
        #endif
    }

    /// Cushioned tap for floating Liquid Glass controls and scroll-to-bottom.
    public static func soft() {
        guard isEnabled else { return }
        #if os(iOS)
        softGenerator.prepare()
        softGenerator.impactOccurred(intensity: 0.8)
        #endif
    }

    /// Assertive physical tap for sending messages, pinning items, and attaching media.
    public static func medium() {
        guard isEnabled else { return }
        #if os(iOS)
        mediumGenerator.prepare()
        mediumGenerator.impactOccurred()
        #endif
    }

    /// Crisp detent tick for pickers, theme switches, segmented controls, and model selection.
    public static func selection() {
        guard isEnabled else { return }
        #if os(iOS)
        selectionGenerator.prepare()
        selectionGenerator.selectionChanged()
        #endif
    }

    /// Positive confirmation pattern (e.g. copied text, saved setting, upload finished).
    public static func success() {
        guard isEnabled else { return }
        #if os(iOS)
        notificationGenerator.prepare()
        notificationGenerator.notificationOccurred(.success)
        #endif
    }

    /// Cautionary double-pulse (e.g. stopping an active run, destructive confirmation).
    public static func warning() {
        guard isEnabled else { return }
        #if os(iOS)
        notificationGenerator.prepare()
        notificationGenerator.notificationOccurred(.warning)
        #endif
    }

    /// Error triple-pulse (e.g. send failed, network error).
    public static func error() {
        guard isEnabled else { return }
        #if os(iOS)
        notificationGenerator.prepare()
        notificationGenerator.notificationOccurred(.error)
        #endif
    }
}
