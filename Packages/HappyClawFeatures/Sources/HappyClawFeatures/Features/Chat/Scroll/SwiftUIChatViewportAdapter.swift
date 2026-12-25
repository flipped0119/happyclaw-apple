import CoreGraphics
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
import SwiftUI

/// Drives the SwiftUI `ScrollView` + `LazyVStack` chat list for `ChatScrollController`.
///
/// Commands go through the mounted `ScrollViewProxy`; geometry comes from the row tracker the
/// list feeds. `rebuildSurface()` bumps `surfaceToken`, which the view folds into the scroll
/// surface's `.id`, so a stranded LazyVStack (blank viewport after background / App Lock,
/// #44/#58/#136) is torn down and re-laid out at the bottom by `.defaultScrollAnchor`.
@MainActor
@Observable
final class SwiftUIChatViewportAdapter: ChatListViewportAdapter {
    static let bottomAnchorId = "chat-bottom-anchor"

    /// Folded into the surface `.id`; only `rebuildSurface()` changes it.
    private(set) var surfaceToken = 0

    @ObservationIgnored let tracker: ChatVisibleRowTracker
    @ObservationIgnored var proxy: ScrollViewProxy?
    /// Id of the last message row, kept for adapters that re-aim instead of remounting.
    @ObservationIgnored var tailMessageId: () -> String? = { nil }
    /// Resolves a message id to its stable `ChatRowKeys` view identifier (`sendKey`).
    @ObservationIgnored var resolveRowKey: (String) -> String = { $0 }
    /// Live accessibility Reduce Motion preference supplied by the hosting `ChatFeatureView`.
    @ObservationIgnored var reduceMotion: () -> Bool = { false }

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
        let targetId = resolveRowKey(messageId)
        perform(animated: animated) { $0.scrollTo(targetId, anchor: unitPoint) }
    }

    /// Remounts: the view folds `surfaceToken` into the surface `.id` and reports `.mount`.
    @discardableResult
    func rebuildSurface() -> Bool {
        tracker.reset()
        proxy = nil
        surfaceToken &+= 1
        return true
    }

    var distanceFromBottom: CGFloat? { tracker.distanceFromBottom }
    var measuredContentHeight: Int? { tracker.measuredContentHeight }
    var viewportOverlapsContent: Bool? { tracker.viewportOverlapsContent }
    var hasVisibleRows: Bool { tracker.hasVisibleRows }
    func isOnScreen(_ messageId: String) -> Bool {
        let rowKey = resolveRowKey(messageId)
        return tracker.isOnScreen(rowKey) || (rowKey != messageId && tracker.isOnScreen(messageId))
    }
    func isAnchorAligned(_ messageId: String) -> Bool {
        let rowKey = resolveRowKey(messageId)
        return tracker.isAnchorAligned(rowKey) || (rowKey != messageId && tracker.isAnchorAligned(messageId))
    }
    func topVisibleId(in messages: [ChatMessage]) -> String? { tracker.topVisibleId(in: messages) }
    func resetMeasurements() { tracker.reset() }

    enum ScrollExecutionMode: Equatable, Sendable {
        case animatedSmoothSpring
        case transactionAnimationsDisabled
    }

    @discardableResult
    func executeWithMotionPolicy(animated: Bool, _ body: () -> Void) -> ScrollExecutionMode {
        let shouldReduceMotion = reduceMotion()
        if animated, !shouldReduceMotion {
            withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: shouldReduceMotion)) { body() }
            return .animatedSmoothSpring
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { body() }
            return .transactionAnimationsDisabled
        }
    }

    private func perform(animated: Bool, _ body: (ScrollViewProxy) -> Void) {
        guard let proxy else { return }
        _ = executeWithMotionPolicy(animated: animated) { body(proxy) }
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
