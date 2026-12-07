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

    public enum InitialPlacement: Equatable, Sendable {
        case bottom
        case anchor(messageId: String)
    }

    /// Decides where opening — or resuming — a session should land.
    ///
    /// A remembered anchor is honoured only while that message is still part of the loaded
    /// page: asking the viewport to scroll to an id SwiftUI cannot resolve is a no-op, which
    /// would silently leave it wherever the restored offset put it. "The user was already at
    /// the bottom" is recorded as *no* anchor, so it falls through to the newest message.
    public static func resolveInitialPlacement(
        rememberedAnchorId: String?,
        loadedMessageIds: Set<String>
    ) -> InitialPlacement {
        guard let rememberedAnchorId, loadedMessageIds.contains(rememberedAnchorId) else {
            return .bottom
        }
        return .anchor(messageId: rememberedAnchorId)
    }

    /// What leaving a session should do to its remembered reading position.
    public enum ReadAnchorUpdate: Equatable, Sendable {
        /// The position is unknown (no row reported visible yet): keep whatever was stored.
        case keep
        /// The viewport was following the bottom: forget the anchor, so the next visit lands
        /// on the newest message.
        case clear
        case set(messageId: String)
    }

    /// The update worth persisting for a session the user is leaving.
    ///
    /// Following the bottom clears the anchor instead of pinning whatever row happened to be on
    /// screen. Not following but with no visible row known (the rows were torn down before the
    /// snapshot) keeps the previous record: an unknown position must never delete a real one.
    public static func anchorToRemember(
        isFollowingBottom: Bool,
        topVisibleMessageId: String?,
        isRestoringAnchor: Bool = false
    ) -> ReadAnchorUpdate {
        // Mid-restore the list may still sit on the bottom rows it was first built at; what is
        // on screen then says nothing about where the user was reading.
        if isRestoringAnchor { return .keep }
        if isFollowingBottom { return .clear }
        guard let topVisibleMessageId else { return .keep }
        return .set(messageId: topVisibleMessageId)
    }

    /// How the chat view answers a "content arrived" request from the store (a session was
    /// selected, or its messages were restored from the cache or the network).
    public enum PlacementRequestResponse: Equatable, Sendable {
        /// First landing for this session: go to the remembered anchor, or the newest message.
        case applyInitialPlacement
        /// Already following the bottom: stay on the newest message.
        case followBottom
        /// The user is parked in the history (a restored anchor or their own scroll): stay put.
        /// New messages are counted by the jump-to-bottom button instead.
        case ignore
    }

    /// Content arriving is not a request to leave the reading position. Only explicit intents
    /// (sending a message, tapping jump-to-bottom) use the unconditional scroll-to-bottom path.
    public static func resolvePlacementRequest(
        hasMessages: Bool,
        hasSettledInitialScroll: Bool,
        isFollowingBottom: Bool
    ) -> PlacementRequestResponse {
        guard hasMessages else { return .ignore }
        if !hasSettledInitialScroll { return .applyInitialPlacement }
        return isFollowingBottom ? .followBottom : .ignore
    }

    /// A view that follows the bottom but has drifted away from it without the user scrolling
    /// (rows below measured taller than `LazyVStack` estimated) must be pinned again; otherwise
    /// it sits in the history while still treated as "at the bottom".
    ///
    /// A programmatic jump into the history (in-chat search, restoring a reading anchor) also
    /// leaves the bottom without a finger on the list; it must never be undone here.
    public static func shouldRepinToBottom(
        isWithinReArm: Bool,
        isStranded: Bool,
        isFollowingBottom: Bool,
        isUserScrolling: Bool,
        hasSettledInitialScroll: Bool,
        isProgrammaticJump: Bool
    ) -> Bool {
        !isWithinReArm && !isStranded && isFollowingBottom && !isUserScrolling && hasSettledInitialScroll
            && !isProgrammaticJump
    }

    public enum ContentArrivalLanding: Equatable, Sendable {
        /// Already landed and following the newest message: stay on it.
        case stayAtBottom
        /// First content for this landing: honour the remembered reading position.
        case applyInitialPlacement
    }

    /// What the first messages of a landing do (e.g. a session restored from the cache after
    /// the view appeared empty). A view that has already landed and is following the bottom
    /// must not be pulled back into the history by a remembered anchor.
    public static func resolveContentArrivalLanding(
        hasSettledInitialScroll: Bool,
        isFollowingBottom: Bool
    ) -> ContentArrivalLanding {
        hasSettledInitialScroll && isFollowingBottom ? .stayAtBottom : .applyInitialPlacement
    }

    public enum AnchorRestoreCheck: Equatable, Sendable {
        /// The anchor is on screen: done.
        case landed
        /// Aim at the anchor again (layout may still be settling).
        case retry
        /// Rows are on screen, just not the anchor: leave the reader there.
        case keepPosition
        /// Nothing is on screen: land on the newest message rather than show a blank list.
        case fallBackToBottom
    }

    /// Checks a restored reading position against measured geometry. `viewportOverlapsContent`
    /// is `nil` before the scroll view has reported its geometry.
    public static func checkAnchorRestore(
        isAnchorOnScreen: Bool,
        hasVisibleRows: Bool,
        viewportOverlapsContent: Bool?,
        canRetry: Bool
    ) -> AnchorRestoreCheck {
        if isAnchorOnScreen { return .landed }
        if canRetry { return .retry }
        if hasVisibleRows, viewportOverlapsContent != false { return .keepPosition }
        return .fallBackToBottom
    }
}
