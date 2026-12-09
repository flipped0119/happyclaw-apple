import CoreGraphics
import HappyClawCore
import HappyClawKit
import SwiftUI

/// Drives the SwiftUI `ScrollView` + `LazyVStack` chat list for `ChatScrollController`.
///
/// Commands go through the mounted `ScrollViewProxy`; geometry comes from the row tracker the
/// list feeds. `rebuildSurface()` re-materializes rows in place by aiming at the tail row and
/// then the bottom anchor; nothing is remounted.
@MainActor
final class SwiftUIChatViewportAdapter: ChatListViewportAdapter {
    static let bottomAnchorId = "chat-bottom-anchor"

    let tracker: ChatVisibleRowTracker
    var proxy: ScrollViewProxy?
    /// Id of the last message row, used to re-materialize a blank viewport.
    var tailMessageId: () -> String? = { nil }

    init(tracker: ChatVisibleRowTracker = ChatVisibleRowTracker()) {
        self.tracker = tracker
    }

    func scrollToBottom(animated: Bool) {
        perform(animated: animated) { $0.scrollTo(Self.bottomAnchorId, anchor: .bottom) }
    }

    func scrollTo(_ messageId: String, anchor: ChatScrollAnchor, animated: Bool) {
        let unitPoint: UnitPoint = switch anchor {
        case .top: .top
        case .center: .center
        case .bottom: .bottom
        }
        perform(animated: animated) { $0.scrollTo(messageId, anchor: unitPoint) }
    }

    func rebuildSurface() {
        guard let proxy else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if let tail = tailMessageId() { proxy.scrollTo(tail, anchor: .bottom) }
            proxy.scrollTo(Self.bottomAnchorId, anchor: .bottom)
        }
    }

    var distanceFromBottom: CGFloat? { tracker.distanceFromBottom }
    var measuredContentHeight: Int? { tracker.measuredContentHeight }
    var viewportOverlapsContent: Bool? { tracker.viewportOverlapsContent }
    var hasVisibleRows: Bool { tracker.hasVisibleRows }
    func isOnScreen(_ messageId: String) -> Bool { tracker.isOnScreen(messageId) }
    func isAnchorAligned(_ messageId: String) -> Bool { tracker.isAnchorAligned(messageId) }
    func topVisibleId(in messages: [ChatMessage]) -> String? { tracker.topVisibleId(in: messages) }
    func resetMeasurements() { tracker.reset() }

    private func perform(animated: Bool, _ body: (ScrollViewProxy) -> Void) {
        guard let proxy else { return }
        if animated {
            withAnimation(.easeOut(duration: 0.20)) { body(proxy) }
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { body(proxy) }
        }
    }
}

extension HCChatScrollPolicy.ScrollPhaseKind {
    init(_ phase: ScrollPhase) {
        switch phase {
        case .idle: self = .idle
        case .tracking: self = .tracking
        case .interacting: self = .interacting
        case .decelerating: self = .decelerating
        case .animating: self = .animating
        @unknown default: self = .idle
        }
    }
}
