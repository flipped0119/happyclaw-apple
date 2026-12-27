import Observation
import SwiftUI
import HappyClawCore

/// Tracks whether the chat list is actively scrolling so leaf user-bubble text views can disable
/// `textSelection` during scroll gestures and restore it once the scroll view comes to rest
/// (Alma `9ca550bd` parity), without invalidating `ChatFeatureView.body` or `ChatMessageRow.body`.
@MainActor
@Observable
public final class ChatScrollSelectionGate {
    public private(set) var isScrolling: Bool = false

    public init() {}

    public func update(scrollPhase: HCChatScrollPolicy.ScrollPhaseKind) {
        let active = scrollPhase != .idle
        if isScrolling != active {
            isScrolling = active
        }
    }

    public func reset() {
        if isScrolling {
            isScrolling = false
        }
    }

    /// Pure policy helper: text selection is disabled while scrolling and enabled once idle.
    public nonisolated static func allowsUserBubbleSelection(isScrolling: Bool) -> Bool {
        !isScrolling
    }
}

private struct ChatScrollSelectionGateKey: EnvironmentKey {
    static let defaultValue: ChatScrollSelectionGate? = nil
}

extension EnvironmentValues {
    public var chatScrollSelectionGate: ChatScrollSelectionGate? {
        get { self[ChatScrollSelectionGateKey.self] }
        set { self[ChatScrollSelectionGateKey.self] = newValue }
    }
}

/// Leaf modifier attached strictly to the user-bubble `Text` so reading `gate.isScrolling` only
/// invalidates the visible user-bubble text leaves on scroll start/stop transitions.
public struct HCUserBubbleScrollAwareSelection: ViewModifier {
    @Environment(\.chatScrollSelectionGate) private var gate

    public init() {}

    public func body(content: Content) -> some View {
        let enabled = ChatScrollSelectionGate.allowsUserBubbleSelection(isScrolling: gate?.isScrolling ?? false)
        if enabled {
            content.textSelection(.enabled)
        } else {
            content.textSelection(.disabled)
        }
    }
}
