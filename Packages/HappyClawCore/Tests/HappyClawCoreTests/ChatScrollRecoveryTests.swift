import CoreGraphics
import Testing
@testable import HappyClawCore

/// Regression: after the app went to the background and came back, the chat showed a blank
/// message area until the user scrolled by hand. The view now rebuilds and re-settles the list
/// after a real background trip, and re-anchors any viewport that shows none of the content.
@Suite("Chat scroll recovery (background resume & session switch)")
struct ChatScrollRecoveryTests {
    @Test("Returning from the background rebuilds followers at bottom and verifies scrolled-up readers")
    func foregroundRecovery() {
        #expect(
            HCChatScrollPolicy.resolveForegroundRecovery(
                hasMessages: true, didEnterBackground: true, isFollowingBottom: true
            ) == .rebuildAtBottom
        )
        // A reader who scrolled up keeps their reading position when rows are visible,
        // and verifies / rebuilds if `LazyVStack` left a blank viewport.
        #expect(
            HCChatScrollPolicy.resolveForegroundRecovery(
                hasMessages: true, didEnterBackground: true, isFollowingBottom: false
            ) == .verifyVisibleOrRebuild
        )
        // `.inactive` alone (banner, Control Centre, app-switcher peek) never triggers recovery.
        #expect(
            HCChatScrollPolicy.resolveForegroundRecovery(
                hasMessages: true, didEnterBackground: false, isFollowingBottom: true
            ) == .none
        )
        #expect(
            HCChatScrollPolicy.resolveForegroundRecovery(
                hasMessages: true, didEnterBackground: false, isFollowingBottom: false
            ) == .none
        )
        #expect(
            HCChatScrollPolicy.resolveForegroundRecovery(
                hasMessages: false, didEnterBackground: true, isFollowingBottom: true
            ) == .none
        )
    }

    @Test("Foreground viewport check keeps visible history untouched and rebuilds blank viewports")
    func foregroundViewportCheck() {
        #expect(
            HCChatScrollPolicy.checkForegroundViewport(
                hasVisibleRows: true, viewportOverlapsContent: true, canWait: true
            ) == .visible
        )
        #expect(
            HCChatScrollPolicy.checkForegroundViewport(
                hasVisibleRows: true, viewportOverlapsContent: nil, canWait: false
            ) == .visible
        )
        // No visible rows: wait while layout may still settle, then rebuild.
        #expect(
            HCChatScrollPolicy.checkForegroundViewport(
                hasVisibleRows: false, viewportOverlapsContent: true, canWait: true
            ) == .wait
        )
        #expect(
            HCChatScrollPolicy.checkForegroundViewport(
                hasVisibleRows: false, viewportOverlapsContent: true, canWait: false
            ) == .rebuild
        )
        // Viewport outside content never counts as visible even if a stale flag says rows exist.
        #expect(
            HCChatScrollPolicy.checkForegroundViewport(
                hasVisibleRows: true, viewportOverlapsContent: false, canWait: true
            ) == .wait
        )
        #expect(
            HCChatScrollPolicy.checkForegroundViewport(
                hasVisibleRows: true, viewportOverlapsContent: false, canWait: false
            ) == .rebuild
        )
    }

    @Test("Bottom settle is incomplete when stranded past end with zero distance")
    func bottomSettleRequiresVisibleOverlappingRows() {
        // Stranded past content end reports distance == 0; must NOT count as settled.
        #expect(
            !HCChatScrollPolicy.isBottomSettleComplete(
                distanceFromBottom: 0, hasVisibleRows: false, viewportOverlapsContent: false
            )
        )
        #expect(
            !HCChatScrollPolicy.isBottomSettleComplete(
                distanceFromBottom: 0, hasVisibleRows: false, viewportOverlapsContent: true
            )
        )
        #expect(
            !HCChatScrollPolicy.isBottomSettleComplete(
                distanceFromBottom: 0, hasVisibleRows: true, viewportOverlapsContent: false
            )
        )
        #expect(
            !HCChatScrollPolicy.isBottomSettleComplete(
                distanceFromBottom: nil, hasVisibleRows: true, viewportOverlapsContent: true
            )
        )
        #expect(
            !HCChatScrollPolicy.isBottomSettleComplete(
                distanceFromBottom: HCChatScrollPolicy.followReArmThreshold + 1,
                hasVisibleRows: true,
                viewportOverlapsContent: true
            )
        )
        // At bottom with visibly rendered overlapping rows: complete.
        #expect(
            HCChatScrollPolicy.isBottomSettleComplete(
                distanceFromBottom: 0, hasVisibleRows: true, viewportOverlapsContent: true
            )
        )
        #expect(
            HCChatScrollPolicy.isBottomSettleComplete(
                distanceFromBottom: HCChatScrollPolicy.followReArmThreshold,
                hasVisibleRows: true,
                viewportOverlapsContent: nil
            )
        )
        // Without trailing non-message content, the last message row itself must be on screen.
        #expect(
            !HCChatScrollPolicy.isBottomSettleComplete(
                distanceFromBottom: 0,
                hasVisibleRows: true,
                viewportOverlapsContent: true,
                hasTrailingNonMessageContent: false,
                isLastMessageOnScreen: false
            )
        )
        // With trailing non-message content (live streaming turn or inline error banner) pushing
        // the last message off screen, reaching the bottom with visible overlapping rows completes
        // without looping forever.
        #expect(
            HCChatScrollPolicy.isBottomSettleComplete(
                distanceFromBottom: 0,
                hasVisibleRows: true,
                viewportOverlapsContent: true,
                hasTrailingNonMessageContent: true,
                isLastMessageOnScreen: false
            )
        )
    }

    @Test("Foreground recovery state initialized locked marks pendingRecovery immediately")
    func foregroundRecoveryStateInitLockedSetsPendingRecovery() {
        var state = HCChatForegroundRecoveryState(isSceneActive: false, isLocked: true)
        #expect(state.pendingRecovery == true)
        #expect(state.didBecomeActive(hasMessages: true, isFollowingBottom: true) == .none)
        #expect(state.setLocked(false, hasMessages: true, isFollowingBottom: true) == .rebuildAtBottom)
        #expect(state.pendingRecovery == false)
    }

    @Test("App Lock unlock while scene is still inactive defers recovery until active")
    func foregroundRecoveryStateHandlesFaceIDInactiveRace() {
        var state = HCChatForegroundRecoveryState(isSceneActive: true, isLocked: false)
        state.didBecomeInactive()
        state.didEnterBackground()
        #expect(state.setLocked(true, hasMessages: true, isFollowingBottom: true) == .none)

        // Scene returns active while still locked: must wait for unlock.
        #expect(state.didBecomeActive(hasMessages: true, isFollowingBottom: true) == .none)

        // Face ID sheet turns scene inactive and unlocks BEFORE scene returns active.
        state.didBecomeInactive()
        #expect(state.setLocked(false, hasMessages: true, isFollowingBottom: true) == .none)
        #expect(state.pendingRecovery == true)

        // Face ID dismisses and scene becomes active: recovery runs now and clears pending flag.
        #expect(state.didBecomeActive(hasMessages: true, isFollowingBottom: true) == .rebuildAtBottom)
        #expect(state.pendingRecovery == false)
        #expect(state.didBecomeActive(hasMessages: true, isFollowingBottom: true) == .none)
    }

    @Test("Cold start with App Lock recovers once unlocked and active")
    func foregroundRecoveryStateHandlesColdStartAppLock() {
        var state = HCChatForegroundRecoveryState()
        // Initial onChange(initial: true) reports locked + active on launch.
        #expect(state.setLocked(true, hasMessages: true, isFollowingBottom: false) == .none)
        #expect(state.didBecomeActive(hasMessages: true, isFollowingBottom: false) == .none)
        // Unlocking while active immediately triggers verification for a scrolled-up reader.
        #expect(state.setLocked(false, hasMessages: true, isFollowingBottom: false) == .verifyVisibleOrRebuild)
        #expect(state.pendingRecovery == false)
    }

    @Test("Inactive peek without entering background or locking never triggers recovery")
    func foregroundRecoveryStateIgnoresInactiveOnlyPeek() {
        var state = HCChatForegroundRecoveryState(isSceneActive: true, isLocked: false)
        state.didBecomeInactive()
        #expect(state.didBecomeActive(hasMessages: true, isFollowingBottom: true) == .none)
        #expect(state.didBecomeActive(hasMessages: true, isFollowingBottom: false) == .none)
    }

    @Test("A viewport past the end of the content is stranded")
    func strandedPastEnd() {
        // 2000pt of messages, but the restored offset shows 3100...3800: nothing on screen.
        #expect(
            HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: 3_000, contentHeight: 2_000, containerHeight: 800,
                topInset: 100, bottomInset: 0
            )
        )
        // Above the start of the content.
        #expect(
            HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: -900, contentHeight: 2_000, containerHeight: 800,
                topInset: 100, bottomInset: 0
            )
        )
    }

    @Test("Legitimate offsets are never treated as stranded")
    func legitimateOffsetsAreNotStranded() {
        // Resting at the top under a 100pt bar.
        #expect(
            !HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: -100, contentHeight: 2_000, containerHeight: 800,
                topInset: 100, bottomInset: 34
            )
        )
        // Resting at the bottom: max offset = content + bottom inset - container.
        #expect(
            !HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: 2_000 + 34 - 800, contentHeight: 2_000, containerHeight: 800,
                topInset: 100, bottomInset: 34
            )
        )
        // Rubber-banding past the bottom while the last rows are still visible.
        #expect(
            !HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: 1_500, contentHeight: 2_000, containerHeight: 800,
                topInset: 100, bottomInset: 34
            )
        )
        // Short thread that fits on screen.
        #expect(
            !HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: -100, contentHeight: 300, containerHeight: 800,
                topInset: 100, bottomInset: 34
            )
        )
        // No content or no measured container yet.
        #expect(
            !HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: 500, contentHeight: 0, containerHeight: 800,
                topInset: 100, bottomInset: 34
            )
        )
        #expect(
            !HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: 500, contentHeight: 2_000, containerHeight: 0,
                topInset: 0, bottomInset: 0
            )
        )
    }

    @Test("An unsettled list or an empty-to-populated tail snaps without animation")
    func bottomScrollSnapsUntilSettled() {
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: false, hasSettledInitialScroll: false, previousTailId: nil, newTailId: nil
            ) == .ignore
        )
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: true, hasSettledInitialScroll: false, previousTailId: nil, newTailId: "m-50"
            ) == .settleWithoutAnimation
        )
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: true, hasSettledInitialScroll: false, previousTailId: "m-49", newTailId: "m-50"
            ) == .settleWithoutAnimation
        )
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: true, hasSettledInitialScroll: true, previousTailId: nil, newTailId: "m-1"
            ) == .settleWithoutAnimation
        )
    }

    @Test("A new message in a settled list animates")
    func bottomScrollAnimatesOnceSettled() {
        #expect(
            HCChatScrollPolicy.resolveBottomScroll(
                hasMessages: true, hasSettledInitialScroll: true, previousTailId: "m-49", newTailId: "m-50"
            ) == .animateToBottom
        )
    }

    @Test("Content arriving after a landing keeps a bottom follower at the bottom")
    func contentArrivalLanding() {
        #expect(
            HCChatScrollPolicy.resolveContentArrivalLanding(hasSettledInitialScroll: true, isFollowingBottom: true)
                == .stayAtBottom
        )
        // First messages of this landing (view appeared empty): use the remembered anchor.
        #expect(
            HCChatScrollPolicy.resolveContentArrivalLanding(hasSettledInitialScroll: false, isFollowingBottom: true)
                == .applyInitialPlacement
        )
        #expect(
            HCChatScrollPolicy.resolveContentArrivalLanding(hasSettledInitialScroll: true, isFollowingBottom: false)
                == .applyInitialPlacement
        )
    }

    @Test("A restored anchor is verified; a blank list falls back to the newest message")
    func anchorRestoreCheck() {
        func check(onScreen: Bool = false, rows: Bool = false, overlaps: Bool? = true, retry: Bool = false)
            -> HCChatScrollPolicy.AnchorRestoreCheck {
            HCChatScrollPolicy.checkAnchorRestore(
                isAnchorOnScreen: onScreen, hasVisibleRows: rows,
                viewportOverlapsContent: overlaps, canRetry: retry
            )
        }
        #expect(check(onScreen: true) == .landed)
        #expect(check(onScreen: true, retry: true) == .landed)
        #expect(check(rows: true, retry: true) == .retry)
        // Out of retries: rows on screen keep the reader there…
        #expect(check(rows: true) == .keepPosition)
        #expect(check(rows: true, overlaps: nil) == .keepPosition)
        // …but a blank list (no rows, or a viewport outside the content) never stays.
        #expect(check(rows: false) == .fallBackToBottom)
        #expect(check(rows: true, overlaps: false) == .fallBackToBottom)
    }

    @Test("Stranded viewport defers while foreground verification owns recovery")
    func arbitratorDefersStrandedRecoveryDuringForegroundVerification() {
        var arbitrator = HCChatSurfaceRecoveryArbitrator(maxConsecutiveRebuilds: 2)
        arbitrator.beginForegroundVerification()

        // Geometry reporting stranded during the verification window must NOT jump to bottom or
        // spend rebuild budget: verification stays the single owner to restore the reading anchor.
        #expect(arbitrator.resolveStrandedViewport() == .deferToForegroundVerification)
        #expect(arbitrator.consecutiveRebuilds == 0)

        // When verification confirms the viewport is still blank, it consumes one shared rebuild.
        #expect(arbitrator.consumeVerificationRebuild() == .rebuildAndReanchor)
        #expect(arbitrator.isVerifyingForeground == false)
        #expect(arbitrator.consecutiveRebuilds == 1)

        // Once the anchor lands visibly, the window closes and the budget resets.
        arbitrator.markViewportVisible()
        #expect(arbitrator.inForegroundRecoveryWindow == false)
        #expect(arbitrator.consecutiveRebuilds == 0)
    }

    @Test("Foreground and stranded rebuilds share a single bounded budget")
    func arbitratorSharesRebuildBudgetAcrossRecoveryPaths() {
        var arbitrator = HCChatSurfaceRecoveryArbitrator(maxConsecutiveRebuilds: 2)

        // 1st rebuild: foreground bottom recovery.
        #expect(arbitrator.beginForegroundBottomRebuild() == true)
        #expect(arbitrator.consecutiveRebuilds == 1)

        // 2nd rebuild: viewport still stranded inside the foreground recovery window.
        #expect(arbitrator.resolveStrandedViewport() == .rebuildAtBottom)
        #expect(arbitrator.consecutiveRebuilds == 2)

        // 3rd attempt: budget exhausted — falls back to lightweight settle without teardown.
        #expect(arbitrator.resolveStrandedViewport() == .settleAtBottomWithoutRebuild)
        #expect(arbitrator.beginForegroundBottomRebuild() == false)
        arbitrator.beginForegroundVerification()
        #expect(arbitrator.consumeVerificationRebuild() == .settleAtBottomWithoutRebuild)
        #expect(arbitrator.consecutiveRebuilds == 2)

        // Background or session switch resets the budget cleanly.
        arbitrator.resetForSessionOrBackground()
        #expect(arbitrator.consecutiveRebuilds == 0)
        #expect(arbitrator.inForegroundRecoveryWindow == false)
        #expect(arbitrator.isVerifyingForeground == false)
        #expect(arbitrator.beginForegroundBottomRebuild() == true)
    }

    @Test("Stranded viewport outside foreground recovery window settles without tearing down ScrollView")
    func arbitratorAvoidsRebuildsOutsideForegroundRecoveryWindow() {
        var arbitrator = HCChatSurfaceRecoveryArbitrator(maxConsecutiveRebuilds: 2)

        // Normal session scrolling or session-switch anchor fallback never triggers a full rebuild.
        #expect(arbitrator.resolveStrandedViewport() == .settleAtBottomWithoutRebuild)
        #expect(arbitrator.consecutiveRebuilds == 0)
    }

    @Test("Jump-to-bottom button hides during active bottom settle and shows for history or failed settle")
    func jumpToBottomButtonVisibilityPolicy() {
        var runs = HCChatPlacementRuns()
        #expect(!runs.isSettlingBottom)
        let bottomRun = runs.begin(.bottom)
        #expect(runs.isSettlingBottom)
        #expect(!runs.isRestoringAnchor)

        // While actively settling at bottom and following: suppress transient flicker even if
        // LazyVStack temporarily reports dist > threshold mid-measurement.
        #expect(
            !HCChatScrollPolicy.showsJumpToBottomButton(
                hasContent: true,
                isFarFromBottom: true,
                isFollowingBottom: true,
                isSettlingBottom: runs.isSettlingBottom
            )
        )

        // User scrolls away or anchor restore starts: button appears immediately.
        let anchorRun = runs.begin(.anchor)
        #expect(!runs.isSettlingBottom)
        #expect(runs.isRestoringAnchor)
        #expect(
            HCChatScrollPolicy.showsJumpToBottomButton(
                hasContent: true,
                isFarFromBottom: false,
                isFollowingBottom: false,
                isSettlingBottom: runs.isSettlingBottom
            )
        )

        // After bottom settle finishes: hidden at bottom, visible if still genuinely far from bottom.
        runs.finish(bottomRun) // stale token does not disturb anchorRun
        #expect(runs.isRestoringAnchor)
        runs.finish(anchorRun)
        #expect(!runs.isSettlingBottom)
        #expect(
            !HCChatScrollPolicy.showsJumpToBottomButton(
                hasContent: true,
                isFarFromBottom: false,
                isFollowingBottom: true,
                isSettlingBottom: runs.isSettlingBottom
            )
        )
        #expect(
            HCChatScrollPolicy.showsJumpToBottomButton(
                hasContent: true,
                isFarFromBottom: true,
                isFollowingBottom: true,
                isSettlingBottom: runs.isSettlingBottom
            )
        )
        #expect(
            !HCChatScrollPolicy.showsJumpToBottomButton(
                hasContent: false,
                isFarFromBottom: true,
                isFollowingBottom: false,
                isSettlingBottom: false
            )
        )
    }

    @Test("Session switch preserves newly mounted proxy for immediate anchor restore")
    func scrollSurfaceProxyBindingPreservesNewSessionOnSwitch() {
        var binding = HCScrollSurfaceProxyBinding<String>()
        binding.bind("proxy-A0", forSurface: "session-A#0")
        #expect(binding.proxy(forSurface: "session-A#0") == "proxy-A0")

        // SwiftUI mounts replacement surface B#0 before onChange(of: activeSessionKey)
        // and before outgoing A#0 runs onDisappear.
        binding.bind("proxy-B0", forSurface: "session-B#0")
        binding.unbind(surface: "session-A#0")
        binding.invalidateIfStale(currentSurface: "session-B#0")

        // Immediate remembered-anchor restore on session B must resolve B's live proxy,
        // never nil and never A's detached proxy.
        #expect(binding.proxy(forSurface: "session-B#0") == "proxy-B0")
        #expect(binding.proxy(forSurface: "session-A#0") == nil)
    }

    @Test("Foreground rebuild invalidates outgoing proxy until replacement surface mounts")
    func scrollSurfaceProxyBindingBlocksDetachedProxyAcrossRebuild() {
        var binding = HCScrollSurfaceProxyBinding<String>()
        binding.bind("proxy-A0", forSurface: "session-A#0")

        // Generation increments from 0 -> 1 before the rebuilt ScrollView mounts.
        binding.invalidateIfStale(currentSurface: "session-A#1")
        #expect(binding.proxy(forSurface: "session-A#1") == nil)
        #expect(binding.proxy(forSurface: "session-A#0") == nil)

        // Replacement surface mounts and binds its fresh proxy.
        binding.bind("proxy-A1", forSurface: "session-A#1")
        #expect(binding.proxy(forSurface: "session-A#1") == "proxy-A1")

        // Late onDisappear from outgoing A#0 cannot clear A#1.
        binding.unbind(surface: "session-A#0")
        #expect(binding.proxy(forSurface: "session-A#1") == "proxy-A1")

        // Real disappear of A#1 unbinds cleanly.
        binding.unbind(surface: "session-A#1")
        #expect(binding.proxy(forSurface: "session-A#1") == nil)
    }

    @Test("BottomSettleTracker requires consecutive stable ticks at unchanged content height")
    func bottomSettleTrackerWaitsForStableContentHeight() {
        var tracker = HCChatScrollPolicy.BottomSettleTracker(requiredStableTicks: 2)

        // First tick at bottom with estimated height: must wait for stability.
        #expect(
            tracker.record(
                distanceFromBottom: 0,
                measuredContentHeight: 12_000,
                hasVisibleRows: true,
                viewportOverlapsContent: true,
                isLastMessageOnScreen: true
            ) == .waitForStability
        )

        // Next tick LazyVStack grew contentHeight after measuring tall tail rows: must scroll again.
        #expect(
            tracker.record(
                distanceFromBottom: 0,
                measuredContentHeight: 12_340,
                hasVisibleRows: true,
                viewportOverlapsContent: true,
                isLastMessageOnScreen: true
            ) == .scrollAgain
        )

        // Still short of bottom after growth: keeps scrolling.
        #expect(
            tracker.record(
                distanceFromBottom: 140,
                measuredContentHeight: 12_340,
                hasVisibleRows: true,
                viewportOverlapsContent: true,
                isLastMessageOnScreen: false
            ) == .scrollAgain
        )

        // Two consecutive ticks at bottom with unchanged measured contentHeight -> settled.
        #expect(
            tracker.record(
                distanceFromBottom: 4,
                measuredContentHeight: 12_340,
                hasVisibleRows: true,
                viewportOverlapsContent: true,
                isLastMessageOnScreen: true
            ) == .waitForStability
        )
        #expect(
            tracker.record(
                distanceFromBottom: 0,
                measuredContentHeight: 12_340,
                hasVisibleRows: true,
                viewportOverlapsContent: true,
                isLastMessageOnScreen: true
            ) == .settled
        )
    }

    @Test("BottomSettleTracker resets stability when rows disappear or viewport strands")
    func bottomSettleTrackerResetsOnBlankViewport() {
        var tracker = HCChatScrollPolicy.BottomSettleTracker(requiredStableTicks: 2)

        #expect(
            tracker.record(
                distanceFromBottom: 0,
                measuredContentHeight: 8_000,
                hasVisibleRows: true,
                viewportOverlapsContent: true,
                isLastMessageOnScreen: true
            ) == .waitForStability
        )
        // Stranded viewport reports distance == 0 with no visible rows -> resets and scrolls again.
        #expect(
            tracker.record(
                distanceFromBottom: 0,
                measuredContentHeight: 8_000,
                hasVisibleRows: false,
                viewportOverlapsContent: false,
                isLastMessageOnScreen: false
            ) == .scrollAgain
        )
        // Requires full two stable ticks again after recovering.
        #expect(
            tracker.record(
                distanceFromBottom: 0,
                measuredContentHeight: 8_000,
                hasVisibleRows: true,
                viewportOverlapsContent: true,
                isLastMessageOnScreen: true
            ) == .waitForStability
        )
        #expect(
            tracker.record(
                distanceFromBottom: 0,
                measuredContentHeight: 8_000,
                hasVisibleRows: true,
                viewportOverlapsContent: true,
                isLastMessageOnScreen: true
            ) == .settled
        )
    }

    @Test("AnchorRestoreTracker waits for aligned top position and stable content height before landing")
    func anchorRestoreTrackerRequiresAlignmentAndHeightStability() {
        var tracker = HCChatScrollPolicy.AnchorRestoreTracker(requiredStableTicks: 2)

        // Anchor not yet on screen while LazyVStack measures -> retry.
        #expect(
            tracker.record(
                isAnchorOnScreen: false,
                isAnchorAligned: false,
                measuredContentHeight: 20_000,
                hasVisibleRows: true,
                viewportOverlapsContent: true,
                canRetry: true
            ) == .retry
        )
        // Anchor is on screen after a .center jump, but sits in the lower half -> retry to align .top.
        #expect(
            tracker.record(
                isAnchorOnScreen: true,
                isAnchorAligned: false,
                measuredContentHeight: 22_000,
                hasVisibleRows: true,
                viewportOverlapsContent: true,
                canRetry: true
            ) == .retry
        )
        // Aligned on first tick -> wait for stability.
        #expect(
            tracker.record(
                isAnchorOnScreen: true,
                isAnchorAligned: true,
                measuredContentHeight: 24_000,
                hasVisibleRows: true,
                viewportOverlapsContent: true,
                canRetry: true
            ) == .waitForStability
        )
        // Content height grew while rows above materialized -> re-aim to keep top aligned.
        #expect(
            tracker.record(
                isAnchorOnScreen: true,
                isAnchorAligned: true,
                measuredContentHeight: 24_600,
                hasVisibleRows: true,
                viewportOverlapsContent: true,
                canRetry: true
            ) == .retry
        )
        // Two consecutive ticks at unchanged height -> landed.
        #expect(
            tracker.record(
                isAnchorOnScreen: true,
                isAnchorAligned: true,
                measuredContentHeight: 24_600,
                hasVisibleRows: true,
                viewportOverlapsContent: true,
                canRetry: true
            ) == .waitForStability
        )
        #expect(
            tracker.record(
                isAnchorOnScreen: true,
                isAnchorAligned: true,
                measuredContentHeight: 24_600,
                hasVisibleRows: true,
                viewportOverlapsContent: true,
                canRetry: true
            ) == .landed
        )
    }

    @Test("AnchorRestoreTracker falls back on blank viewport and keeps position when retries exhaust")
    func anchorRestoreTrackerExhaustionOutcomes() {
        var blankTracker = HCChatScrollPolicy.AnchorRestoreTracker()
        #expect(
            blankTracker.record(
                isAnchorOnScreen: false,
                isAnchorAligned: false,
                measuredContentHeight: 10_000,
                hasVisibleRows: false,
                viewportOverlapsContent: false,
                canRetry: false
            ) == .fallBackToBottom
        )

        var visibleTracker = HCChatScrollPolicy.AnchorRestoreTracker()
        #expect(
            visibleTracker.record(
                isAnchorOnScreen: false,
                isAnchorAligned: false,
                measuredContentHeight: 10_000,
                hasVisibleRows: true,
                viewportOverlapsContent: true,
                canRetry: false
            ) == .keepPosition
        )

        var onScreenTracker = HCChatScrollPolicy.AnchorRestoreTracker()
        #expect(
            onScreenTracker.record(
                isAnchorOnScreen: true,
                isAnchorAligned: false,
                measuredContentHeight: 10_000,
                hasVisibleRows: true,
                viewportOverlapsContent: true,
                canRetry: false
            ) == .landed
        )
    }
}
