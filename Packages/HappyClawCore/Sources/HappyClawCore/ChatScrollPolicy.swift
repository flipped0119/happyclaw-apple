import CoreGraphics
import Foundation

/// Pure state machine governing chat auto-scroll and jump-to-bottom visibility
/// (adapted from Hermex `ChatScrollPolicy`, MIT).
///
/// Prevents auto-scroll from fighting the user when they swipe up during streaming
/// or expand thinking/tool disclosures mid-conversation.
public enum HCChatScrollPolicy {
    public static let bottomDetectionThreshold: CGFloat = 80
    public static let streamingBottomDetectionThreshold: CGFloat = 150
    public static let followReArmThreshold: CGFloat = 14

    public struct FollowLatch: Equatable, Sendable {
        public var isFollowing: Bool
        public var ignoresCoastingGesture: Bool

        public init(isFollowing: Bool = true, ignoresCoastingGesture: Bool = false) {
            self.isFollowing = isFollowing
            self.ignoresCoastingGesture = ignoresCoastingGesture
        }
    }

    public enum FollowEvent: Equatable, Sendable {
        case reset
        case userScrollBegin
        case userScrollEnd(isAtBottom: Bool)
        case geometryChanged(distanceFromBottom: CGFloat, isStreaming: Bool, isUserInteracting: Bool)
    }

    public static func resolveFollow(current: FollowLatch, event: FollowEvent) -> FollowLatch {
        var next = current
        switch event {
        case .reset:
            next.isFollowing = true
            next.ignoresCoastingGesture = true
        case .userScrollBegin:
            next.isFollowing = false
            next.ignoresCoastingGesture = false
        case let .userScrollEnd(isAtBottom):
            next.isFollowing = isAtBottom || current.isFollowing
            next.ignoresCoastingGesture = false
        case let .geometryChanged(distance, isStreaming, isUserInteracting):
            let threshold = isStreaming ? streamingBottomDetectionThreshold : bottomDetectionThreshold
            if distance <= followReArmThreshold {
                next.isFollowing = true
                next.ignoresCoastingGesture = false
            } else if distance > threshold {
                if !current.ignoresCoastingGesture || isUserInteracting {
                    next.isFollowing = false
                }
            }
        }
        return next
    }

    public static func showsJumpToBottom(
        distanceFromBottom: CGFloat,
        isStreaming: Bool,
        isFollowing: Bool,
        hasContent: Bool
    ) -> Bool {
        guard hasContent else { return false }
        let threshold = isStreaming ? streamingBottomDetectionThreshold : bottomDetectionThreshold
        return distanceFromBottom > threshold && (!isStreaming || !isFollowing)
    }

    public enum BottomScrollBehavior: Equatable, Sendable {
        case ignore
        case settleWithoutAnimation
        case animateToBottom
    }

    /// Decides whether scrolling to the bottom should be skipped, snapped without animation,
    /// or animated smoothly. Initial empty-to-populated session loads and unsettled session
    /// switches MUST snap without animation so `LazyVStack` + `.defaultScrollAnchor(.bottom)`
    /// materializes the bottom-most rows instead of stranding the viewport in blank offset space.
    public static func resolveBottomScroll(
        hasMessages: Bool,
        hasSettledInitialScroll: Bool,
        previousTailId: String?,
        newTailId: String?
    ) -> BottomScrollBehavior {
        guard hasMessages else { return .ignore }
        if !hasSettledInitialScroll {
            return .settleWithoutAnimation
        }
        if previousTailId == nil, newTailId != nil {
            return .settleWithoutAnimation
        }
        return .animateToBottom
    }

    public enum ForegroundScrollRecovery: Equatable, Sendable {
        case none
        case resettleWithoutAnimation
    }

    /// Decides whether returning to the foreground has to re-settle the chat scroll position.
    ///
    /// While the app sits in the background the system reclaims the off-screen rows of the
    /// message `LazyVStack`. On resume `ScrollView` restores the `contentOffset` captured
    /// before backgrounding, but the recycled rows have not been laid out again yet, so the
    /// restored offset can exceed the (temporarily collapsed) content size and the viewport
    /// ends up stranded in blank offset space. Nothing re-anchors it afterwards — `onAppear`
    /// does not fire again on resume — so the message area stays blank until the user scrolls
    /// by hand. Re-settling without animation forces the bottom-most rows to materialize.
    ///
    /// `.inactive` alone (notification centre pulldown, incoming-call banner, app switcher
    /// peek) does not reclaim rows, so it must NOT re-settle: doing so would throw away the
    /// reading position every time a banner slides past.
    public static func resolveForegroundRecovery(
        hasMessages: Bool,
        didEnterBackground: Bool
    ) -> ForegroundScrollRecovery {
        guard hasMessages, didEnterBackground else { return .none }
        return .resettleWithoutAnimation
    }
}
