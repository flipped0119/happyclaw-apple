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

    /// Decides how a bottom-scroll request is carried out. A session that has not settled its
    /// first scroll yet, or a tail that just went from empty to populated, MUST snap without
    /// animation: `LazyVStack` only knows estimated row heights at that point, so an animated
    /// scroll aims at a guessed offset and can leave the viewport in blank space.
    public static func resolveBottomScroll(
        hasMessages: Bool,
        hasSettledInitialScroll: Bool,
        previousTailId: String?,
        newTailId: String?
    ) -> BottomScrollBehavior {
        guard hasMessages else { return .ignore }
        if !hasSettledInitialScroll { return .settleWithoutAnimation }
        if previousTailId == nil, newTailId != nil { return .settleWithoutAnimation }
        return .animateToBottom
    }

    public enum ForegroundScrollRecovery: Equatable, Sendable {
        /// Keep the scroll view as it is.
        case none
        /// Rebuild the scroll view and settle it at the newest message without animation.
        case rebuildAtBottom
    }

    /// Decides what returning to the foreground does to the message list.
    ///
    /// After a real stay in the background the restored `ScrollView` may keep a `contentOffset`
    /// that no longer matches its (re-measured) `LazyVStack` content, leaving the viewport in
    /// blank space; `onAppear` does not run again on resume, so nothing re-anchors it. A reader
    /// who was following the newest message loses nothing when the list is rebuilt at the
    /// bottom. A reader who scrolled up keeps the position; `isViewportStranded` covers them.
    /// `.inactive` alone (banners, Control Centre, app-switcher peek) never triggers it.
    public static func resolveForegroundRecovery(
        hasMessages: Bool,
        didEnterBackground: Bool,
        isFollowingBottom: Bool
    ) -> ForegroundScrollRecovery {
        guard hasMessages, didEnterBackground, isFollowingBottom else { return .none }
        return .rebuildAtBottom
    }

    /// True when the visible part of the scroll view (container minus its insets) does not
    /// overlap the content at all: the list has content, but none of it is on screen.
    /// A legitimate offset (top, bottom, rubber-banding by a finger) always overlaps it.
    public static func isViewportStranded(
        contentOffsetY: CGFloat,
        contentHeight: CGFloat,
        containerHeight: CGFloat,
        topInset: CGFloat,
        bottomInset: CGFloat
    ) -> Bool {
        guard contentHeight > 0, containerHeight > topInset + bottomInset else { return false }
        let visibleTop = contentOffsetY + topInset
        let visibleBottom = contentOffsetY + containerHeight - bottomInset
        return visibleTop >= contentHeight || visibleBottom <= 0
    }
}
