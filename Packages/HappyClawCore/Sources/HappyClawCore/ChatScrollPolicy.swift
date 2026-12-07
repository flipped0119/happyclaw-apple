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

    // Timing constants shared between ChatFeatureView and recovery policies.
    public static let foregroundVerifyIntervalMs: Int = 120
    public static let foregroundVerifyMaxAttempts: Int = 3
    /// Interval between consecutive bottom-settle geometry checks.
    public static let bottomSettleIntervalMs: Int = 120
    /// Bounded retry cap for bottom settle (early-exits as soon as `bottomSettleRequiredStableTicks`
    /// consecutive ticks hold steady; worst-case 15 * 120ms = 1.8s for long `LazyVStack` histories,
    /// immediately cancelled on user scroll or session switch).
    public static let bottomSettleMaxAttempts: Int = 15
    /// Consecutive stable ticks at an unchanged content height required before concluding a bottom settle.
    public static let bottomSettleRequiredStableTicks: Int = 2
    public static let jumpToBottomAnimationDelayMs: Int = 220
    public static let jumpToBottomSettleMaxAttempts: Int = 10
    public static let repinSyncDelayMs: Int = 60
    public static let repinMaxAttempts: Int = 2
    public static let anchorRestoreInitialDelayMs: Int = 80
    public static let anchorRestoreFirstVerifyDelayMs: Int = 250
    public static let anchorRestoreRetryVerifyDelayMs: Int = 160
    /// Bounded retry cap for cold-start / long-history anchor restore (early-exits once
    /// `anchorRestoreRequiredStableTicks` consecutive samples hold steady; worst-case
    /// 250 + 10 * 160 = 1.85s, immediately cancelled on user scroll or explicit jump).
    public static let anchorRestoreMaxRetries: Int = 10
    /// Consecutive stable ticks at an unchanged content height required before concluding an anchor restore.
    public static let anchorRestoreRequiredStableTicks: Int = 2
    public static let programmaticJumpGuardMs: Int = 350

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

    /// Pure visibility rule for the floating jump-to-bottom button.
    /// Suppresses transient flicker while an active `.bottom` settle/re-pin pass is pinning the
    /// list to the newest message, while still surfacing the button immediately when the user
    /// scrolls up, restores an anchor, or settles short of the bottom.
    public static func showsJumpToBottomButton(
        hasContent: Bool,
        isFarFromBottom: Bool,
        isFollowingBottom: Bool,
        isSettlingBottom: Bool
    ) -> Bool {
        guard hasContent else { return false }
        if isSettlingBottom && isFollowingBottom { return false }
        return isFarFromBottom || !isFollowingBottom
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
    /// requiring `hasVisibleRows` and `viewportOverlapsContent != false` prevents exiting early
    /// while the list is still blank. When trailing non-message content (such as a live streaming
    /// turn or an inline error banner) sits below the last message row, reaching the bottom with
    /// visible overlapping rows is complete even if that trailing block pushes the last message
    /// above the viewport.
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
        guard hasVisibleRows, viewportOverlapsContent != false else {
            return false
        }
        return hasTrailingNonMessageContent || isLastMessageOnScreen
    }

    public enum BottomSettleAction: Equatable, Sendable {
        /// Bottom is reached, rows are visibly on screen, and measured content height has held
        /// steady across `requiredStableTicks` consecutive samples.
        case settled
        /// Bottom is currently reached, but another sample is needed to confirm `LazyVStack`
        /// has finished measuring tail rows.
        case waitForStability
        /// Not at the bottom (or content height changed since the last tick): scroll again.
        case scrollAgain
    }

    /// Tracks consecutive stable bottom geometry samples so a bottom settle pass does not exit
    /// on the first frame while `LazyVStack` still holds estimated heights for tail rows.
    public struct BottomSettleTracker: Equatable, Sendable {
        public let requiredStableTicks: Int
        private var stableTicks: Int = 0
        private var lastStableContentHeight: Int?

        public init(requiredStableTicks: Int = HCChatScrollPolicy.bottomSettleRequiredStableTicks) {
            self.requiredStableTicks = max(1, requiredStableTicks)
        }

        public mutating func record(
            distanceFromBottom: CGFloat?,
            measuredContentHeight: Int?,
            hasVisibleRows: Bool,
            viewportOverlapsContent: Bool?,
            hasTrailingNonMessageContent: Bool = false,
            isLastMessageOnScreen: Bool = true
        ) -> BottomSettleAction {
            guard HCChatScrollPolicy.isBottomSettleComplete(
                distanceFromBottom: distanceFromBottom,
                hasVisibleRows: hasVisibleRows,
                viewportOverlapsContent: viewportOverlapsContent,
                hasTrailingNonMessageContent: hasTrailingNonMessageContent,
                isLastMessageOnScreen: isLastMessageOnScreen
            ) else {
                stableTicks = 0
                lastStableContentHeight = nil
                return .scrollAgain
            }
            if let lastHeight = lastStableContentHeight,
               let currentHeight = measuredContentHeight,
               currentHeight != lastHeight {
                stableTicks = 0
                lastStableContentHeight = currentHeight
                return .scrollAgain
            }
            if lastStableContentHeight == nil {
                lastStableContentHeight = measuredContentHeight
            }
            stableTicks += 1
            return stableTicks >= requiredStableTicks ? .settled : .waitForStability
        }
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

    public enum AnchorRestoreAction: Equatable, Sendable {
        /// The anchor is on screen, aligned near the top, and measured content height has held
        /// steady across `requiredStableTicks` consecutive samples.
        case landed
        /// The anchor is currently on screen and aligned, but another sample is needed to confirm
        /// `LazyVStack` has finished measuring surrounding rows.
        case waitForStability
        /// Re-aim at the anchor (not yet on screen, not aligned, or content height shifted).
        case retry
        /// Retry cap reached, anchor still missing, but other rows are visibly on screen: stay put.
        case keepPosition
        /// Retry cap reached and nothing is on screen: fall back to the newest message.
        case fallBackToBottom
    }

    /// Tracks consecutive stable anchor geometry samples so an anchor restore does not exit
    /// prematurely on the first frame while `LazyVStack` is still measuring rows above the anchor.
    public struct AnchorRestoreTracker: Equatable, Sendable {
        public let requiredStableTicks: Int
        private var stableTicks: Int = 0
        private var lastStableContentHeight: Int?

        public init(requiredStableTicks: Int = HCChatScrollPolicy.anchorRestoreRequiredStableTicks) {
            self.requiredStableTicks = max(1, requiredStableTicks)
        }

        public mutating func record(
            isAnchorOnScreen: Bool,
            isAnchorAligned: Bool = true,
            measuredContentHeight: Int?,
            hasVisibleRows: Bool,
            viewportOverlapsContent: Bool?,
            canRetry: Bool
        ) -> AnchorRestoreAction {
            guard isAnchorOnScreen && isAnchorAligned else {
                stableTicks = 0
                lastStableContentHeight = nil
                if canRetry { return .retry }
                if isAnchorOnScreen { return .landed }
                if hasVisibleRows, viewportOverlapsContent != false { return .keepPosition }
                return .fallBackToBottom
            }
            if let lastHeight = lastStableContentHeight,
               let currentHeight = measuredContentHeight,
               currentHeight != lastHeight {
                stableTicks = 0
                lastStableContentHeight = currentHeight
                return canRetry ? .retry : .landed
            }
            if lastStableContentHeight == nil {
                lastStableContentHeight = measuredContentHeight
            }
            stableTicks += 1
            if stableTicks >= requiredStableTicks {
                return .landed
            }
            return canRetry ? .waitForStability : .landed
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

    /// A programmatic bottom settle or re-pin pass is actively landing on the newest message.
    public var isSettlingBottom: Bool { current?.kind == .bottom }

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

/// Keyed registry binding a live `ScrollViewProxy` (or test double) to its scroll-surface
/// identity (`"\(sessionKey)#\(generation)"`).
///
/// Keying by surface identity guarantees:
/// 1. Switching sessions or rebuilding the scroll surface never dispatches to a detached
///    outgoing proxy: queries for the new surface return `nil` until that surface mounts.
/// 2. An outgoing surface's late `.onDisappear` cannot clobber the replacement surface's proxy
///    because `unbind(surface:)` only clears when the bound surface matches.
/// 3. Session-switch handlers calling `invalidateIfStale(currentSurface:)` after the new
///    surface has already mounted preserve the new proxy instead of wiping it to `nil`.
public struct HCScrollSurfaceProxyBinding<Proxy> {
    public private(set) var boundSurfaceID: String?
    private var boundProxy: Proxy?

    public init() {}

    public mutating func bind(_ proxy: Proxy, forSurface surfaceID: String) {
        boundSurfaceID = surfaceID
        boundProxy = proxy
    }

    public mutating func unbind(surface surfaceID: String) {
        guard boundSurfaceID == surfaceID else { return }
        boundSurfaceID = nil
        boundProxy = nil
    }

    public mutating func invalidateIfStale(currentSurface surfaceID: String) {
        guard boundSurfaceID != surfaceID else { return }
        boundSurfaceID = nil
        boundProxy = nil
    }

    public func proxy(forSurface surfaceID: String) -> Proxy? {
        guard boundSurfaceID == surfaceID else { return nil }
        return boundProxy
    }
}

extension HCScrollSurfaceProxyBinding: Sendable where Proxy: Sendable {}

