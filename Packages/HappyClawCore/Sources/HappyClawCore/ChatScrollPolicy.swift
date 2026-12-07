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
    /// Worst-case settle loop budget (`20 * 120ms = 2.4s`) while `LazyVStack` measures tall tail
    /// rows on initial mount or foreground rebuild. Exits in 2 stable ticks (240ms) on the fast path.
    public static let bottomSettleMaxTicks: Int = 20
    public static let bottomSettleTickIntervalMs: Int = 120
    /// Remembered-anchor restore budget (`250ms` initial check + up to `11 * 160ms` retries = `2.01s`).
    /// Settles in 2 consecutive stable ticks (~410ms after the 80ms layout settle) on the fast path.
    public static let anchorRestoreMaxTicks: Int = 12
    public static let anchorRestoreFirstTickDelayMs: Int = 250
    public static let anchorRestoreTickIntervalMs: Int = 160
    /// Maximum points an anchor row's leading edge may extend above the visible viewport top
    /// (for example, slightly under a top bar inset) and still count as top-aligned.
    public static let anchorTopInsetTolerance: CGFloat = 30
    /// Maximum fraction of viewport height from the top edge where a `.top`-restored anchor's
    /// leading edge may land (tighter than `topVisibleId`'s 50% cutoff so a row peeking near
    /// the bottom edge is never mistaken for an aligned restore).
    public static let anchorUpperViewportFraction: CGFloat = 0.45
    /// Interval between bounded post-settle bottom re-pin checks while `LazyVStack` finishes
    /// expanding rows below the viewport.
    public static let repinCheckIntervalMs: Int = 80

    /// Pure boolean scroll-position bucket observed by `onScrollGeometryChange`.
    ///
    /// Deliberately excludes raw `contentHeight` so per-token streaming updates and minor
    /// `LazyVStack` height adjustments do not trigger repeated geometry callbacks on the main
    /// thread; height-aware re-pin budgeting reads measured height on demand instead.
    public struct BottomBucket: Equatable, Sendable {
        public let isWithinReArm: Bool
        public let isFarFromBottom: Bool
        public let isStranded: Bool

        public init(isWithinReArm: Bool, isFarFromBottom: Bool, isStranded: Bool) {
            self.isWithinReArm = isWithinReArm
            self.isFarFromBottom = isFarFromBottom
            self.isStranded = isStranded
        }
    }

    /// Unobscured vertical viewport band in scroll content coordinates.
    ///
    /// Per SwiftUI's `ScrollGeometry` contract, `containerSize` already excludes `contentInsets`
    /// (`containerHeight == visibleRect.height - topInset - bottomInset`), while `contentOffset.y`
    /// starts at `-topInset` at the top edge and reaches `contentHeight - containerHeight - topInset`
    /// at the bottom edge. The visible unobscured band in content coordinates is therefore
    /// `[contentOffsetY + topInset, contentOffsetY + topInset + containerHeight]`, matching
    /// `[visibleRect.minY + topInset, visibleRect.maxY - bottomInset]`.
    public struct VisibleVerticalBand: Equatable, Sendable {
        public let top: CGFloat
        public let bottom: CGFloat

        public init(top: CGFloat, bottom: CGFloat) {
            self.top = top
            self.bottom = bottom
        }

        /// Distance from the bottom edge of this unobscured viewport band to the end of the scroll content.
        public func distanceFromBottom(contentHeight: CGFloat) -> CGFloat {
            max(0, contentHeight - bottom)
        }
    }

    /// Computes the unobscured vertical viewport band in content coordinates from SwiftUI
    /// `ScrollGeometry` components (`containerHeight` already excludes `contentInsets`).
    public static func visibleVerticalBand(
        contentOffsetY: CGFloat,
        containerHeight: CGFloat,
        topInset: CGFloat
    ) -> VisibleVerticalBand {
        let top = contentOffsetY + topInset
        let bottom = top + max(0, containerHeight)
        return VisibleVerticalBand(top: top, bottom: bottom)
    }

    /// Distance from the bottom edge of the unobscured viewport to the end of the scroll content.
    public static func distanceFromBottom(
        contentOffsetY: CGFloat,
        contentHeight: CGFloat,
        containerHeight: CGFloat,
        topInset: CGFloat
    ) -> CGFloat {
        visibleVerticalBand(
            contentOffsetY: contentOffsetY,
            containerHeight: containerHeight,
            topInset: topInset
        ).distanceFromBottom(contentHeight: contentHeight)
    }

    /// Evaluates bottom proximity and stranding from SwiftUI `ScrollGeometry` components.
    ///
    /// `containerHeight` already excludes both `topInset` and `bottomInset` per `ScrollGeometry`,
    /// so `bottomInset` does not enter the vertical band or bottom-distance math. When
    /// `containerHeight <= 0` (pre-layout or transiently zero-height container), reports a neutral
    /// non-far, non-stranded bucket rather than falsely treating the list as scrolled away.
    public static func bottomBucket(
        contentOffsetY: CGFloat,
        contentHeight: CGFloat,
        containerHeight: CGFloat,
        topInset: CGFloat
    ) -> BottomBucket {
        guard containerHeight > 0 else {
            return BottomBucket(isWithinReArm: false, isFarFromBottom: false, isStranded: false)
        }
        let band = visibleVerticalBand(
            contentOffsetY: contentOffsetY,
            containerHeight: containerHeight,
            topInset: topInset
        )
        let dist = band.distanceFromBottom(contentHeight: contentHeight)
        let stranded = isStranded(
            visibleTop: band.top,
            visibleBottom: band.bottom,
            contentHeight: contentHeight
        )
        return BottomBucket(
            // A viewport stranded past the end of the content has `dist == 0`, which must never
            // be mistaken for resting at the bottom (it would re-arm following on a blank list).
            isWithinReArm: !stranded && dist <= followReArmThreshold,
            isFarFromBottom: dist > bottomDetectionThreshold,
            isStranded: stranded
        )
    }

    public enum ScrollPhaseKind: Equatable, Sendable {
        case idle
        case tracking
        case interacting
        case decelerating
        case animating
    }

    public enum UserScrollTransition: Equatable, Sendable {
        case none
        case began
        case ended
    }

    /// Resolves whether a scroll phase change starts, continues, or ends a manual user scroll.
    ///
    /// Touch-driven `.tracking` / `.interacting` always begin a user scroll. `.decelerating`
    /// continues an active user scroll after lift-off; when `allowIdleDeceleration` is enabled
    /// (macOS discrete scroll wheels and momentum gestures that can enter `.decelerating`
    /// directly from `.idle`), an idle-to-decelerating transition outside programmatic placement
    /// also begins a user scroll so coasting away from the bottom is never re-pinned. Programmatic
    /// `.animating -> .decelerating` transitions and iOS non-interactive clamps are ignored.
    public static func resolveUserScrollPhase(
        wasUserScrolling: Bool,
        oldPhase: ScrollPhaseKind = .idle,
        newPhase: ScrollPhaseKind,
        allowIdleDeceleration: Bool = false,
        isProgrammaticPlacement: Bool = false
    ) -> (isUserScrolling: Bool, transition: UserScrollTransition) {
        switch newPhase {
        case .tracking, .interacting:
            return (true, wasUserScrolling ? .none : .began)
        case .decelerating:
            if wasUserScrolling {
                return (true, .none)
            }
            if allowIdleDeceleration, oldPhase == .idle, !isProgrammaticPlacement {
                return (true, .began)
            }
            return (false, .none)
        case .idle, .animating:
            return (false, wasUserScrolling ? .ended : .none)
        }
    }

    /// Foreground verification of a scrolled-up reader's viewport after background / App Lock:
    /// re-check every `foregroundVerifyIntervalMs` up to `foregroundVerifyMaxAttempts` times while
    /// `LazyVStack` layout and visibility callbacks settle before deciding the viewport is blank.
    public static let foregroundVerifyIntervalMs: Int = 120
    public static let foregroundVerifyMaxAttempts: Int = 3
    /// User-initiated jump to the newest message: wait for the animated jump, then verify the
    /// landing across at most `jumpToBottomSettleMaxAttempts` settle ticks.
    public static let jumpToBottomAnimationDelayMs: Int = 220
    public static let jumpToBottomSettleMaxAttempts: Int = 10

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
        /// Keep the current reading position if message rows are visibly on screen; otherwise
        /// rebuild the scroll view and re-place it (remembered anchor, falling back to bottom).
        case verifyVisibleOrRebuild
    }

    /// Decides what returning to the foreground does to the message list.
    ///
    /// After a real stay in the background the restored `ScrollView` may keep a `contentOffset`
    /// that no longer matches its (re-measured) `LazyVStack` content, leaving the viewport in
    /// blank space; `onAppear` does not run again on resume, so nothing re-anchors it. A reader
    /// who was following the newest message loses nothing when the list is rebuilt at the
    /// bottom. A reader who scrolled up keeps their exact offset whenever rows are on screen,
    /// but is verified and rebuilt if `LazyVStack` left the viewport blank.
    /// `.inactive` alone (banners, Control Centre, app-switcher peek) never triggers it.
    public static func resolveForegroundRecovery(
        hasMessages: Bool,
        didEnterBackground: Bool,
        isFollowingBottom: Bool
    ) -> ForegroundScrollRecovery {
        guard hasMessages, didEnterBackground else { return .none }
        return isFollowingBottom ? .rebuildAtBottom : .verifyVisibleOrRebuild
    }

    public enum ForegroundViewportCheck: Equatable, Sendable {
        /// Rows are visibly on screen and the viewport overlaps the content: keep the position untouched.
        case visible
        /// Layout or visibility callbacks may still be settling: check again shortly.
        case wait
        /// Nothing is on screen (no materialized visible rows or viewport outside content): rebuild.
        case rebuild
    }

    /// Checks a non-following viewport after returning from background or App Lock.
    /// Preserves the exact reading position when rows are visible (zero drift), and requests
    /// a rebuild when `LazyVStack` left a blank viewport.
    public static func checkForegroundViewport(
        hasVisibleRows: Bool,
        viewportOverlapsContent: Bool?,
        canWait: Bool
    ) -> ForegroundViewportCheck {
        if hasVisibleRows, viewportOverlapsContent != false {
            return .visible
        }
        return canWait ? .wait : .rebuild
    }

    /// True only when a bottom settle has reached the bottom *and* visibly renders content.
    ///
    /// A viewport stranded past the end of the content (`viewport.lowerBound >= contentHeight`)
    /// reports `distanceFromBottom == 0` because `max(0, contentHeight - viewport.upperBound) == 0`;
    /// requiring `viewportOverlapsContent != false` and visible content prevents exiting early
    /// while the list is still blank. When trailing non-message content (`StreamingTurnRow` or an
    /// inline `chatError` banner, which do not register in `visibleRowTracker`) sits below the last
    /// message row, confirmed content overlap (`viewportOverlapsContent == true`) or visible rows
    /// completes settling even if that trailing block pushes all message rows above the viewport.
    public static func isBottomSettleComplete(
        distanceFromBottom: CGFloat?,
        hasVisibleRows: Bool,
        viewportOverlapsContent: Bool?,
        hasTrailingNonMessageContent: Bool = false,
        isLastMessageOnScreen: Bool = true
    ) -> Bool {
        guard let distanceFromBottom, distanceFromBottom <= followReArmThreshold else {
            return false
        }
        guard viewportOverlapsContent != false else {
            return false
        }
        if hasTrailingNonMessageContent {
            return hasVisibleRows || viewportOverlapsContent == true
        }
        return hasVisibleRows && isLastMessageOnScreen
    }

    /// True when the visible band `[visibleTop, visibleBottom]` in content coordinates does not
    /// overlap `[0, contentHeight]` at all: the list has content, the viewport has positive
    /// height, and none of the content is on screen.
    public static func isStranded(
        visibleTop: CGFloat,
        visibleBottom: CGFloat,
        contentHeight: CGFloat
    ) -> Bool {
        guard contentHeight > 0, visibleBottom > visibleTop else { return false }
        return visibleTop >= contentHeight || visibleBottom <= 0
    }

    /// True when the unobscured scroll viewport (`containerHeight`, which already excludes
    /// `topInset` and `bottomInset` per SwiftUI `ScrollGeometry`) does not overlap `[0, contentHeight]`
    /// at all: the list has content, but none of it is on screen.
    ///
    /// Typical top, bottom, and in-bounds offsets overlap `[0, contentHeight]`. Extreme overscroll
    /// on a very short thread can momentarily lift all content off screen and is guarded by
    /// `isUserScrolling` at the call site.
    public static func isViewportStranded(
        contentOffsetY: CGFloat,
        contentHeight: CGFloat,
        containerHeight: CGFloat,
        topInset: CGFloat
    ) -> Bool {
        let band = visibleVerticalBand(
            contentOffsetY: contentOffsetY,
            containerHeight: containerHeight,
            topInset: topInset
        )
        return isStranded(
            visibleTop: band.top,
            visibleBottom: band.bottom,
            contentHeight: contentHeight
        )
    }

    /// True when a programmatic placement (`settleInitialScrollToBottom`, `jumpToBottomAndSettle`,
    /// or `jumpToSearchMatch`) finishes while the viewport is still blank/stranded and no user
    /// scroll is active. Required because `.onScrollGeometryChange(for: ScrollBottomBucket.self)`
    /// is edge-triggered and will not re-fire if stranding began during the placement window.
    ///
    /// - `viewportOverlapsContent == false` is always stranded regardless of trailing content.
    /// - `!hasVisibleRows` only implies a blank viewport when no trailing non-message content
    ///   (`StreamingTurnRow` or an inline `chatError` banner, which do not register in
    ///   `visibleRowTracker`) can legitimately occupy the viewport on its own.
    public static func shouldRecoverStrandedAfterPlacement(
        viewportOverlapsContent: Bool?,
        hasVisibleRows: Bool,
        hasMessages: Bool,
        isUserScrolling: Bool,
        hasTrailingNonMessageContent: Bool = false
    ) -> Bool {
        guard hasMessages, !isUserScrolling else { return false }
        if viewportOverlapsContent == false { return true }
        return !hasVisibleRows && !hasTrailingNonMessageContent
    }

    public struct BottomSyncSnapshot: Equatable, Sendable {
        public let isWithinReArmOfBottom: Bool
        public let isFarFromBottom: Bool
        public let followLatch: FollowLatch
        public let isNearBottom: Bool
        public let clearsUnseenBottomContent: Bool
    }

    /// Computes bottom-proximity and follow state from measured geometry.
    ///
    /// A viewport stranded past the end of content reports `distanceFromBottom == 0`
    /// (`isStranded == true`), which must never re-arm following or hide the jump-to-bottom button;
    /// forcing `isWithinReArmOfBottom = false` and `isFarFromBottom = true` exposes the button as
    /// a manual escape hatch when bounded rebuilds are exhausted.
    public static func resolveBottomSync(
        distanceFromBottom: CGFloat?,
        isStranded: Bool,
        currentFollowLatch: FollowLatch,
        currentIsNearBottom: Bool,
        isRestoringAnchor: Bool,
        isUserScrolling: Bool
    ) -> BottomSyncSnapshot {
        let withinReArm = !isStranded && (distanceFromBottom.map { $0 <= followReArmThreshold } ?? false)
        let far = isStranded || (distanceFromBottom.map { $0 > bottomDetectionThreshold } ?? false)
        var nextLatch = currentFollowLatch
        if withinReArm, !isRestoringAnchor, !isUserScrolling {
            nextLatch = resolveFollow(current: currentFollowLatch, event: .reset)
        }
        var nextIsNearBottom = currentIsNearBottom
        var clearsUnseen = false
        if !isStranded, nextLatch.isFollowing, !currentIsNearBottom {
            nextIsNearBottom = true
            clearsUnseen = true
        }
        return BottomSyncSnapshot(
            isWithinReArmOfBottom: withinReArm,
            isFarFromBottom: far,
            followLatch: nextLatch,
            isNearBottom: nextIsNearBottom,
            clearsUnseenBottomContent: clearsUnseen
        )
    }

    public enum PostBottomSettleOutcome: Equatable, Sendable {
        /// Viewport is blank/stranded and rebuild budget remains: remount the scroll surface at bottom.
        case rebuildAtBottom
        /// Viewport remained blank/stranded after exhausting rebuild budget (or while foreground
        /// verification owns recovery): stop retrying and sync bottom state. `isStranded` is true
        /// only when geometry confirms `viewportOverlapsContent == false`.
        case giveUp(isStranded: Bool)
        /// Viewport is not stranded (or trailing non-message content fills the viewport / user
        /// took over): sync bottom state directly without rebuilding.
        case syncOnly(isStranded: Bool)
    }

    /// Resolves what happens after a bottom-settle loop (`settleInitialScrollToBottom` or
    /// `jumpToBottomAndSettle`) exhausts its ticks without settling cleanly.
    public static func resolvePostBottomSettle(
        viewportOverlapsContent: Bool?,
        hasVisibleRows: Bool,
        hasMessages: Bool,
        isUserScrolling: Bool,
        hasTrailingNonMessageContent: Bool = false,
        arbitrator: inout HCChatSurfaceRecoveryArbitrator
    ) -> PostBottomSettleOutcome {
        let geometryStranded = viewportOverlapsContent == false
        guard shouldRecoverStrandedAfterPlacement(
            viewportOverlapsContent: viewportOverlapsContent,
            hasVisibleRows: hasVisibleRows,
            hasMessages: hasMessages,
            isUserScrolling: isUserScrolling,
            hasTrailingNonMessageContent: hasTrailingNonMessageContent
        ) else {
            return .syncOnly(isStranded: geometryStranded)
        }
        switch arbitrator.resolveStrandedAfterBottomSettle() {
        case .rebuildAtBottom:
            return .rebuildAtBottom
        case .giveUp:
            return .giveUp(isStranded: geometryStranded)
        }
    }

    public enum SearchJumpPostCheckAction: Equatable, Sendable {
        /// Viewport landed with visible content (or trailing non-message content / user took over):
        /// leave the reader at their search match.
        case keepPosition
        /// Viewport is still blank/stranded after the animated jump: perform a single bounded
        /// non-animated retry toward the same searched message rather than jumping back to bottom.
        case retryTargetCenter
    }

    /// Resolves post-jump verification for `jumpToSearchMatch`, preserving the user's detached
    /// reading intent instead of resetting follow-bottom on a stranded animated jump.
    public static func resolvePostSearchJump(
        viewportOverlapsContent: Bool?,
        hasVisibleRows: Bool,
        hasMessages: Bool,
        isUserScrolling: Bool,
        hasTrailingNonMessageContent: Bool = false
    ) -> SearchJumpPostCheckAction {
        shouldRecoverStrandedAfterPlacement(
            viewportOverlapsContent: viewportOverlapsContent,
            hasVisibleRows: hasVisibleRows,
            hasMessages: hasMessages,
            isUserScrolling: isUserScrolling,
            hasTrailingNonMessageContent: hasTrailingNonMessageContent
        ) ? .retryTargetCenter : .keepPosition
    }

    /// Resolves which session (if any) owns the currently mounted scroll surface when persisting a
    /// reading anchor for the active session, preventing session handoffs from writing the outgoing
    /// surface's visible rows into the incoming session.
    public static func anchorPersistenceTarget(
        mountedSurfaceSessionKey: String?,
        activeSessionKey: String?
    ) -> String? {
        guard let mountedSurfaceSessionKey, mountedSurfaceSessionKey == activeSessionKey else {
            return nil
        }
        return mountedSurfaceSessionKey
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

    /// Whether the floating jump-to-bottom button should be visible.
    ///
    /// Suppressed while an initial or foreground-recovery bottom landing is still settling, or
    /// whenever the viewport is already within `followReArmThreshold` of the bottom, so a reader
    /// resting at the newest message never sees a stale jump button.
    public static func shouldShowJumpToBottomButton(
        hasContent: Bool,
        isWithinReArmOfBottom: Bool = false,
        isFarFromBottom: Bool,
        isFollowingBottom: Bool,
        isSettlingToBottom: Bool
    ) -> Bool {
        guard hasContent, !isSettlingToBottom, !isWithinReArmOfBottom else { return false }
        return isFarFromBottom || !isFollowingBottom
    }

    public enum AnchorRestoreAction: Equatable, Sendable {
        /// Anchor is aligned in the upper viewport (or clamped at bottom) and held steady across
        /// consecutive ticks at the same `contentHeight`.
        case landed
        /// Anchor is currently aligned; wait another tick to confirm `LazyVStack` finished
        /// measuring rows above it.
        case waitForStability
        /// Re-aim at the anchor's top edge.
        case retryTop
        /// Briefly aim at `.center` once when the anchor is unmaterialized so `LazyVStack`
        /// measures rows on both sides before the next tick snaps cleanly to `.top`.
        case retryCenter
        /// Out of retries, but valid content rows are visible: leave the reader there.
        case keepPosition
        /// Out of retries and nothing is on screen (or viewport is stranded): land on newest.
        case fallBackToBottom
        /// User touched the list manually: abort restoring immediately.
        case abortedByUser
    }

    /// Verifies remembered-anchor restoration across consecutive stable ticks at unchanged
    /// `contentHeight`, preventing `LazyVStack` height expansion above the anchor from shoving
    /// the target row dozens of messages off-screen right after an early exit.
    public struct AnchorRestoreTracker: Equatable, Sendable {
        public let requiredStableTicks: Int
        public private(set) var stableTicks: Int = 0
        public private(set) var lastMeasuredContentHeight: Int?
        public private(set) var usedCenterNudge: Bool = false
        public private(set) var needsTopAlignmentAfterCenter: Bool = false

        public init(requiredStableTicks: Int = 2) {
            self.requiredStableTicks = max(1, requiredStableTicks)
        }

        public mutating func record(
            isAnchorOnScreen: Bool,
            isAnchorAligned: Bool,
            hasVisibleRows: Bool,
            viewportOverlapsContent: Bool?,
            contentHeight: Int?,
            canRetry: Bool,
            isUserScrolling: Bool = false
        ) -> AnchorRestoreAction {
            if isUserScrolling {
                stableTicks = 0
                return .abortedByUser
            }
            if needsTopAlignmentAfterCenter {
                needsTopAlignmentAfterCenter = false
                stableTicks = 0
                lastMeasuredContentHeight = contentHeight
                if canRetry {
                    return .retryTop
                }
            }
            if isAnchorAligned {
                if let contentHeight, contentHeight > 0 {
                    if lastMeasuredContentHeight == contentHeight {
                        stableTicks += 1
                    } else {
                        stableTicks = 1
                        lastMeasuredContentHeight = contentHeight
                    }
                    if stableTicks >= requiredStableTicks {
                        return .landed
                    }
                    return canRetry ? .waitForStability : .landed
                }
                return canRetry ? .waitForStability : .landed
            }

            stableTicks = 0
            lastMeasuredContentHeight = contentHeight
            if canRetry {
                if !isAnchorOnScreen, !usedCenterNudge {
                    usedCenterNudge = true
                    needsTopAlignmentAfterCenter = true
                    return .retryCenter
                }
                return .retryTop
            }
            if isAnchorOnScreen || (hasVisibleRows && viewportOverlapsContent != false) {
                return .keepPosition
            }
            return .fallBackToBottom
        }
    }

    public enum BottomSettleAction: Equatable, Sendable {
        /// Bottom held steady across the required consecutive ticks at the same `contentHeight`.
        case settled
        /// Currently within re-arm distance with the tail on screen, waiting for another tick
        /// to confirm `LazyVStack` is done measuring rows.
        case waitForStability
        /// Not yet at the bottom (or tail not materialized): snap to the bottom again.
        case scrollAgain
        /// The user started scrolling manually: abort settling immediately and leave control to them.
        case abortedByUser
    }

    /// Tracks consecutive stable bottom ticks during an initial or foreground-recovery landing.
    ///
    /// Requiring consecutive ticks at the same measured `contentHeight` prevents an early exit
    /// on the very first frame when `LazyVStack` still reports estimated heights for unmeasured
    /// tail rows.
    public struct BottomSettleTracker: Equatable, Sendable {
        public let requiredStableTicks: Int
        public private(set) var stableTicks: Int = 0
        public private(set) var lastMeasuredContentHeight: Int?

        public init(requiredStableTicks: Int = 2) {
            self.requiredStableTicks = max(1, requiredStableTicks)
        }

        public mutating func record(
            distanceFromBottom: CGFloat?,
            contentHeight: Int?,
            tailOnScreen: Bool,
            isUserScrolling: Bool = false
        ) -> BottomSettleAction {
            if isUserScrolling {
                stableTicks = 0
                return .abortedByUser
            }
            guard let distanceFromBottom,
                  let contentHeight,
                  contentHeight > 0,
                  tailOnScreen,
                  distanceFromBottom <= HCChatScrollPolicy.followReArmThreshold
            else {
                stableTicks = 0
                lastMeasuredContentHeight = contentHeight
                return .scrollAgain
            }
            if lastMeasuredContentHeight == contentHeight {
                stableTicks += 1
            } else {
                stableTicks = 1
                lastMeasuredContentHeight = contentHeight
            }
            return stableTicks >= requiredStableTicks ? .settled : .waitForStability
        }
    }

    public enum FinalBottomSettleResolution: Equatable, Sendable {
        /// User started dragging during the grace tick; abort without altering bottom/recovery state.
        case abortByUser
        /// The final `.scrollAgain` hop landed on the visible tail within `followReArmThreshold`
        /// (`.waitForStability` when `requiredStableTicks >= 2`, or `.settled` when `1`). Complete
        /// bottom settle cleanly instead of entering post-settle recovery.
        case completeSettled
        /// The final `.scrollAgain` hop still missed the visible tail; run post-settle recovery.
        case runPostSettleRecovery
    }

    /// Resolves the single grace-tick sample taken after a bottom-settle loop's final iteration
    /// emitted `.scrollAgain`.
    ///
    /// Because `.scrollAgain` resets `BottomSettleTracker.stableTicks` to `0`, a single follow-up
    /// sample with `requiredStableTicks >= 2` produces `.waitForStability` (not `.settled`) when
    /// the final scroll succeeded in landing on the visible tail. Both `.waitForStability` and
    /// `.settled` guarantee `tailOnScreen == true && distanceFromBottom <= followReArmThreshold`
    /// and complete cleanly without invoking post-settle recovery.
    public static func resolveFinalBottomSettleSample(
        _ sample: BottomSettleAction
    ) -> FinalBottomSettleResolution {
        switch sample {
        case .abortedByUser:
            return .abortByUser
        case .settled, .waitForStability:
            return .completeSettled
        case .scrollAgain:
            return .runPostSettleRecovery
        }
    }

    /// Bounds automatic bottom re-pins triggered by `LazyVStack` height expansion after initial
    /// settle, guaranteeing convergence without risking a SwiftUI layout feedback loop.
    ///
    /// Convergence guarantee: `consecutiveAttempts` strictly increments on every granted re-pin
    /// regardless of whether `contentHeight` stays constant, grows monotonically, or oscillates
    /// back and forth (`H1 <-> H2`). Once `consecutiveAttempts == maxConsecutiveAttempts`, all
    /// subsequent re-pins are rejected until the viewport genuinely reaches `isWithinReArm` (or
    /// the scroll surface remounts) and calls `reset()`.
    public struct BottomRepinBudget: Equatable, Sendable {
        public let maxAttemptsPerHeight: Int
        public let maxConsecutiveAttempts: Int
        public private(set) var lastContentHeight: Int?
        public private(set) var attemptsForHeight: Int = 0
        public private(set) var consecutiveAttempts: Int = 0

        public init(maxAttemptsPerHeight: Int = 2, maxConsecutiveAttempts: Int = 8) {
            self.maxAttemptsPerHeight = max(1, maxAttemptsPerHeight)
            self.maxConsecutiveAttempts = max(1, maxConsecutiveAttempts)
        }

        public mutating func reset() {
            lastContentHeight = nil
            attemptsForHeight = 0
            consecutiveAttempts = 0
        }

        public mutating func consumeIfAllowed(contentHeight: Int) -> Bool {
            guard contentHeight > 0, consecutiveAttempts < maxConsecutiveAttempts else {
                return false
            }
            if lastContentHeight == contentHeight {
                guard attemptsForHeight < maxAttemptsPerHeight else { return false }
                attemptsForHeight += 1
            } else {
                lastContentHeight = contentHeight
                attemptsForHeight = 1
            }
            consecutiveAttempts += 1
            return true
        }
    }
}

/// Which programmatic placement of the chat list is still landing, and which session the
/// list's scroll state belongs to.
///
/// One placement runs at a time: landing on the newest message, or restoring a remembered
/// reading position. Each retries for a few hundred milliseconds after its first jump, so a
/// placement that has been superseded must find out it is stale instead of pulling the list
/// back. Starting a new run, or any explicit scroll intent (`cancel()`), makes the previous
/// token stale; a stale run's clean-up (`finish`) leaves the current run alone.
///
/// `sessionKey` is the session the view last reset its scroll state for. Selecting another
/// session changes the store's active key, its messages and its placement trigger in one
/// update, and SwiftUI does not promise the order of the matching `onChange` handlers. Only the
/// session-change handler adopts the new key; the others ignore events until it has
/// (`acceptsEvents(forActiveSession:)`), so the order no longer matters.
public struct HCChatPlacementRuns: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case bottom
        case anchor
    }

    public struct Token: Hashable, Sendable {
        fileprivate let id: UInt64
        public let kind: Kind
    }

    public private(set) var current: Token?
    public private(set) var sessionKey: String?
    private var lastID: UInt64 = 0

    public init() {}

    /// A remembered reading position is being restored. While it is, bottom geometry seen
    /// before the jump lands must not re-arm following the newest message.
    public var isRestoringAnchor: Bool { current?.kind == .anchor }

    /// A landing on the newest message is still settling.
    public var isSettlingToBottom: Bool { current?.kind == .bottom }

    /// Starts a placement run; any run still landing becomes stale.
    public mutating func begin(_ kind: Kind) -> Token {
        lastID &+= 1
        let token = Token(id: lastID, kind: kind)
        current = token
        return token
    }

    public func isCurrent(_ token: Token) -> Bool { current == token }

    /// A run ended on its own. Does nothing when the run was already superseded or cancelled.
    public mutating func finish(_ token: Token) {
        if current == token { current = nil }
    }

    /// An explicit scroll intent (jump to bottom, search jump, a finger on the list, leaving
    /// the page): whatever placement is landing stops here.
    public mutating func cancel() {
        current = nil
    }

    /// The view reset its scroll state for `sessionKey`; any run for the previous session stops.
    public mutating func adoptSession(_ sessionKey: String?) {
        current = nil
        self.sessionKey = sessionKey
    }

    /// Whether a content or tail event belongs to the session the scroll state was set up for.
    public func acceptsEvents(forActiveSession activeSessionKey: String?) -> Bool {
        sessionKey == activeSessionKey
    }
}

/// Coordinates foreground scroll recovery across `scenePhase` and App Lock transitions.
///
/// On iOS, Face ID / Touch ID makes the scene `.inactive` (and raises the privacy shield window)
/// and often transitions `isLocked` to `false` *before* the scene becomes `.active` again. On cold
/// launch with App Lock enabled, `isLocked` also starts `true` without any prior `.background`
/// transition. Tracking a single pending-recovery flag and consuming it only when the scene is
/// both active and unlocked closes both races without triggering on `.inactive`-only peeks.
public struct HCChatForegroundRecoveryState: Equatable, Sendable {
    public private(set) var pendingRecovery: Bool = false
    public private(set) var isSceneActive: Bool = false
    public private(set) var isLocked: Bool = false

    public init(isSceneActive: Bool = false, isLocked: Bool = false) {
        self.isSceneActive = isSceneActive
        self.isLocked = isLocked
        if isLocked {
            self.pendingRecovery = true
        }
    }

    public mutating func didEnterBackground() {
        isSceneActive = false
        pendingRecovery = true
    }

    public mutating func didBecomeInactive() {
        isSceneActive = false
    }

    public mutating func setLocked(
        _ locked: Bool,
        hasMessages: Bool,
        isFollowingBottom: Bool
    ) -> HCChatScrollPolicy.ForegroundScrollRecovery {
        isLocked = locked
        if locked {
            pendingRecovery = true
            return .none
        }
        return consumeIfReady(hasMessages: hasMessages, isFollowingBottom: isFollowingBottom)
    }

    public mutating func didBecomeActive(
        hasMessages: Bool,
        isFollowingBottom: Bool
    ) -> HCChatScrollPolicy.ForegroundScrollRecovery {
        isSceneActive = true
        return consumeIfReady(hasMessages: hasMessages, isFollowingBottom: isFollowingBottom)
    }

    private mutating func consumeIfReady(
        hasMessages: Bool,
        isFollowingBottom: Bool
    ) -> HCChatScrollPolicy.ForegroundScrollRecovery {
        guard isSceneActive, !isLocked, pendingRecovery else { return .none }
        pendingRecovery = false
        return HCChatScrollPolicy.resolveForegroundRecovery(
            hasMessages: hasMessages,
            didEnterBackground: true,
            isFollowingBottom: isFollowingBottom
        )
    }
}

/// Arbitrates foreground verification and stranded-viewport recovery so only one path owns the
/// `ScrollView` at a time and scroll-surface rebuilds share a single bounded budget.
///
/// - While foreground verification is running (for a scrolled-up reader returning from background
///   or App Lock), stranded-viewport geometry callbacks defer to it so the reader's remembered
///   reading anchor is restored rather than racing into a double rebuild or jumping to the bottom.
/// - Outside a recent foreground recovery window (normal scrolling or session-switch anchor
///   fallback), a stranded viewport settles lightly at the bottom without tearing down the
///   `LazyVStack` or discarding measured row heights.
/// - Rebuilds across foreground bottom recovery, foreground verification, and post-resume
///   stranded recovery share one consecutive cap (`maxConsecutiveRebuilds`) that resets once
///   rows are visibly rendered or the session/scene changes.
public struct HCChatSurfaceRecoveryArbitrator: Equatable, Sendable {
    public enum StrandedAction: Equatable, Sendable {
        /// Foreground verification is active and owns recovery (restoring the remembered anchor).
        case deferToForegroundVerification
        /// Inside a recent foreground recovery window with rebuild budget remaining: rebuild the
        /// scroll surface and settle at the newest message.
        case rebuildAtBottom
        /// Normal session scrolling or rebuild budget exhausted: settle at the bottom without
        /// tearing down the scroll view.
        case settleAtBottomWithoutRebuild
    }

    public enum VerificationRebuildAction: Equatable, Sendable {
        /// Rebuild budget remains: rebuild the scroll surface and re-apply initial placement
        /// (remembered anchor, falling back to bottom).
        case rebuildAndReanchor
        /// Rebuild budget exhausted: settle at the bottom without another teardown.
        case settleAtBottomWithoutRebuild
    }

    public enum PostSettleStrandedAction: Equatable, Sendable {
        /// Consecutive rebuild budget remains: tear down and remount the scroll surface at the
        /// bottom to rescue a wedged `UIScrollView`.
        case rebuildAtBottom
        /// Foreground verification owns recovery, or consecutive rebuild budget is exhausted:
        /// stop retrying instead of recursing back into another bottom settle loop.
        case giveUp
    }

    public let maxConsecutiveRebuilds: Int
    public private(set) var isVerifyingForeground: Bool = false
    public private(set) var inForegroundRecoveryWindow: Bool = false
    public private(set) var consecutiveRebuilds: Int = 0

    public init(maxConsecutiveRebuilds: Int = 2) {
        self.maxConsecutiveRebuilds = max(0, maxConsecutiveRebuilds)
    }

    /// Claims a rebuild for a bottom-following foreground resume. Returns `false` when the
    /// consecutive rebuild cap has been reached, signalling a lightweight settle instead.
    public mutating func beginForegroundBottomRebuild() -> Bool {
        isVerifyingForeground = false
        inForegroundRecoveryWindow = true
        guard consecutiveRebuilds < maxConsecutiveRebuilds else { return false }
        consecutiveRebuilds += 1
        return true
    }

    public mutating func beginForegroundVerification() {
        isVerifyingForeground = true
        inForegroundRecoveryWindow = true
    }

    public mutating func endForegroundVerification() {
        isVerifyingForeground = false
    }

    public mutating func consumeVerificationRebuild() -> VerificationRebuildAction {
        isVerifyingForeground = false
        guard consecutiveRebuilds < maxConsecutiveRebuilds else {
            return .settleAtBottomWithoutRebuild
        }
        consecutiveRebuilds += 1
        return .rebuildAndReanchor
    }

    public mutating func resolveStrandedViewport() -> StrandedAction {
        if isVerifyingForeground {
            return .deferToForegroundVerification
        }
        if inForegroundRecoveryWindow, consecutiveRebuilds < maxConsecutiveRebuilds {
            consecutiveRebuilds += 1
            return .rebuildAtBottom
        }
        return .settleAtBottomWithoutRebuild
    }

    /// Resolves a viewport that remains blank/stranded after a bottom-settle loop exhausted its
    /// scroll ticks.
    ///
    /// Unlike `resolveStrandedViewport()` — which prefers lightweight bottom settling outside
    /// `inForegroundRecoveryWindow` — exhausting a bottom-settle loop is an explicit bounded
    /// exception that permits a scroll-surface rebuild even in a normal session, because calling
    /// lightweight settling again would recurse back into the same settle loop. Sharing
    /// `maxConsecutiveRebuilds` keeps recovery strictly bounded and yields to foreground
    /// verification whenever one is active.
    public mutating func resolveStrandedAfterBottomSettle() -> PostSettleStrandedAction {
        if isVerifyingForeground {
            return .giveUp
        }
        guard consecutiveRebuilds < maxConsecutiveRebuilds else {
            return .giveUp
        }
        consecutiveRebuilds += 1
        return .rebuildAtBottom
    }

    public mutating func markViewportVisible() {
        inForegroundRecoveryWindow = false
        consecutiveRebuilds = 0
    }

    public mutating func resetForSessionOrBackground() {
        isVerifyingForeground = false
        inForegroundRecoveryWindow = false
        consecutiveRebuilds = 0
    }
}
