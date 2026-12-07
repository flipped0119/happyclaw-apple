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
        // A tall live streaming turn filling the entire viewport pushes every ChatMessageRow above
        // the viewport (`hasVisibleRows == false`), yet confirmed content overlap at the bottom
        // completes settling immediately — while unmeasured (`nil`) or stranded (`false`) overlap
        // still does not settle.
        #expect(
            HCChatScrollPolicy.isBottomSettleComplete(
                distanceFromBottom: 0,
                hasVisibleRows: false,
                viewportOverlapsContent: true,
                hasTrailingNonMessageContent: true,
                isLastMessageOnScreen: false
            )
        )
        #expect(
            !HCChatScrollPolicy.isBottomSettleComplete(
                distanceFromBottom: 0,
                hasVisibleRows: false,
                viewportOverlapsContent: nil,
                hasTrailingNonMessageContent: true,
                isLastMessageOnScreen: false
            )
        )
        #expect(
            !HCChatScrollPolicy.isBottomSettleComplete(
                distanceFromBottom: 0,
                hasVisibleRows: false,
                viewportOverlapsContent: false,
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
        // 2000pt of messages, but the restored offset shows 3100...3900: nothing on screen.
        #expect(
            HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: 3_000, contentHeight: 2_000, containerHeight: 800,
                topInset: 100
            )
        )
        // Above the start of the content.
        #expect(
            HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: -900, contentHeight: 2_000, containerHeight: 800,
                topInset: 100
            )
        )
    }

    @Test("Legitimate offsets are never treated as stranded")
    func legitimateOffsetsAreNotStranded() {
        // Resting at the top under a 100pt bar (`containerHeight` already excludes insets).
        #expect(
            !HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: -100, contentHeight: 2_000, containerHeight: 800,
                topInset: 100
            )
        )
        // Resting at the bottom under SwiftUI's `ScrollGeometry` contract:
        // max offset = contentHeight - containerHeight - topInset.
        #expect(
            !HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: 2_000 - 800 - 100, contentHeight: 2_000, containerHeight: 800,
                topInset: 100
            )
        )
        // Compact viewport with keyboard open (`containerHeight` is small relative to `topInset`):
        // visible band stays `[0, 120]` rather than collapsing/inverting, and an offset past the
        // end still detects stranding rather than being silently ignored as degenerate.
        let compactBand = HCChatScrollPolicy.visibleVerticalBand(
            contentOffsetY: -116, containerHeight: 120, topInset: 116
        )
        #expect(compactBand.top == 0)
        #expect(compactBand.bottom == 120)
        #expect(
            !HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: -116, contentHeight: 2_000, containerHeight: 120,
                topInset: 116
            )
        )
        #expect(
            HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: 3_000, contentHeight: 2_000, containerHeight: 120,
                topInset: 116
            )
        )
        // Rubber-banding past the bottom while the last rows are still visible.
        #expect(
            !HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: 1_500, contentHeight: 2_000, containerHeight: 800,
                topInset: 100
            )
        )
        // Short thread that fits on screen.
        #expect(
            !HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: -100, contentHeight: 300, containerHeight: 800,
                topInset: 100
            )
        )
        // No content or no measured container yet.
        #expect(
            !HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: 500, contentHeight: 0, containerHeight: 800,
                topInset: 100
            )
        )
        #expect(
            !HCChatScrollPolicy.isViewportStranded(
                contentOffsetY: 500, contentHeight: 2_000, containerHeight: 0,
                topInset: 0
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

    @Test("Jump-to-bottom button is suppressed while settling or already within re-arm distance of the bottom")
    func jumpToBottomSuppressedWhileSettlingOrAtBottom() {
        #expect(
            !HCChatScrollPolicy.shouldShowJumpToBottomButton(
                hasContent: true, isWithinReArmOfBottom: false, isFarFromBottom: true, isFollowingBottom: true, isSettlingToBottom: true
            )
        )
        // Already resting at the bottom (within followReArmThreshold) never shows the jump button,
        // even if follow latch temporarily dropped or has not re-armed yet.
        #expect(
            !HCChatScrollPolicy.shouldShowJumpToBottomButton(
                hasContent: true, isWithinReArmOfBottom: true, isFarFromBottom: false, isFollowingBottom: false, isSettlingToBottom: false
            )
        )
        #expect(
            HCChatScrollPolicy.shouldShowJumpToBottomButton(
                hasContent: true, isWithinReArmOfBottom: false, isFarFromBottom: true, isFollowingBottom: true, isSettlingToBottom: false
            )
        )
        #expect(
            HCChatScrollPolicy.shouldShowJumpToBottomButton(
                hasContent: true, isWithinReArmOfBottom: false, isFarFromBottom: false, isFollowingBottom: false, isSettlingToBottom: false
            )
        )
        #expect(
            !HCChatScrollPolicy.shouldShowJumpToBottomButton(
                hasContent: false, isWithinReArmOfBottom: false, isFarFromBottom: true, isFollowingBottom: false, isSettlingToBottom: false
            )
        )
    }

    @Test("Non-interactive decelerating transitions never start a user scroll")
    func userScrollPhaseIgnoresSpuriousDeceleration() {
        // Direct .idle -> .decelerating or .animating -> .decelerating (UIKit layout clamp on
        // foreground rebuild) must not begin a user scroll or detach bottom follow mode.
        let spuriousFromIdle = HCChatScrollPolicy.resolveUserScrollPhase(wasUserScrolling: false, newPhase: .decelerating)
        #expect(!spuriousFromIdle.isUserScrolling)
        #expect(spuriousFromIdle.transition == .none)

        let backToIdle = HCChatScrollPolicy.resolveUserScrollPhase(wasUserScrolling: false, newPhase: .idle)
        #expect(!backToIdle.isUserScrolling)
        #expect(backToIdle.transition == .none)

        // Genuine finger drag: .idle -> .tracking -> .interacting -> .decelerating -> .idle.
        let touchDown = HCChatScrollPolicy.resolveUserScrollPhase(wasUserScrolling: false, newPhase: .tracking)
        #expect(touchDown.isUserScrolling)
        #expect(touchDown.transition == .began)

        let dragging = HCChatScrollPolicy.resolveUserScrollPhase(wasUserScrolling: true, newPhase: .interacting)
        #expect(dragging.isUserScrolling)
        #expect(dragging.transition == .none)

        let coasting = HCChatScrollPolicy.resolveUserScrollPhase(wasUserScrolling: true, newPhase: .decelerating)
        #expect(coasting.isUserScrolling)
        #expect(coasting.transition == .none)

        let settled = HCChatScrollPolicy.resolveUserScrollPhase(wasUserScrolling: true, newPhase: .idle)
        #expect(!settled.isUserScrolling)
        #expect(settled.transition == .ended)

        // macOS wheel / trackpad momentum can enter .decelerating straight from .idle: when
        // allowed outside programmatic placement it begins a user scroll so coasting away from the
        // bottom is never re-pinned, whereas programmatic .animating -> .decelerating is ignored.
        let macWheel = HCChatScrollPolicy.resolveUserScrollPhase(
            wasUserScrolling: false,
            oldPhase: .idle,
            newPhase: .decelerating,
            allowIdleDeceleration: true,
            isProgrammaticPlacement: false
        )
        #expect(macWheel.isUserScrolling)
        #expect(macWheel.transition == .began)

        let macDuringPlacement = HCChatScrollPolicy.resolveUserScrollPhase(
            wasUserScrolling: false,
            oldPhase: .idle,
            newPhase: .decelerating,
            allowIdleDeceleration: true,
            isProgrammaticPlacement: true
        )
        #expect(!macDuringPlacement.isUserScrolling)
        #expect(macDuringPlacement.transition == .none)

        let macFromAnimating = HCChatScrollPolicy.resolveUserScrollPhase(
            wasUserScrolling: false,
            oldPhase: .animating,
            newPhase: .decelerating,
            allowIdleDeceleration: true,
            isProgrammaticPlacement: false
        )
        #expect(!macFromAnimating.isUserScrolling)
        #expect(macFromAnimating.transition == .none)
    }

    @Test("Boolean bottom bucket stays quiet across 200 streaming height updates at the bottom")
    func bottomBucketStaysQuietDuringStreamingGrowth() {
        let containerHeight: CGFloat = 800
        var height: CGFloat = 10_000
        var previous = HCChatScrollPolicy.bottomBucket(
            contentOffsetY: height - containerHeight,
            contentHeight: height,
            containerHeight: containerHeight,
            topInset: 0
        )
        var bucketChanges = 0
        for _ in 0..<200 {
            height += 18
            let next = HCChatScrollPolicy.bottomBucket(
                contentOffsetY: height - containerHeight,
                contentHeight: height,
                containerHeight: containerHeight,
                topInset: 0
            )
            if next != previous {
                bucketChanges += 1
                previous = next
            }
        }
        // Raw contentHeight-in-bucket would have fired 200 callbacks; boolean bucket fires 0.
        #expect(bucketChanges == 0)
        #expect(previous.isWithinReArm)
        #expect(!previous.isFarFromBottom)
        #expect(!previous.isStranded)

        // Crossing out of re-arm distance fires exactly 1 transition.
        let drifted = HCChatScrollPolicy.bottomBucket(
            contentOffsetY: height - containerHeight - 30,
            contentHeight: height,
            containerHeight: containerHeight,
            topInset: 0
        )
        #expect(drifted != previous)
        #expect(!drifted.isWithinReArm)
        #expect(!drifted.isFarFromBottom)
    }

    @Test("A bottom bucket stranded past the end of the content never counts as within re-arm distance")
    func strandedBottomBucketIsNeverWithinReArm() {
        // Resumed `UIScrollView` left past the end of re-measured content: `dist == 0`, but nothing
        // is on screen. It must not re-arm following, or the blank viewport would look "at bottom".
        let stranded = HCChatScrollPolicy.bottomBucket(
            contentOffsetY: 6_000,
            contentHeight: 4_000,
            containerHeight: 800,
            topInset: 0
        )
        #expect(stranded.isStranded)
        #expect(!stranded.isWithinReArm)
        #expect(!stranded.isFarFromBottom)

        let resting = HCChatScrollPolicy.bottomBucket(
            contentOffsetY: 3_200,
            contentHeight: 4_000,
            containerHeight: 800,
            topInset: 0
        )
        #expect(!resting.isStranded)
        #expect(resting.isWithinReArm)

        // Pre-layout / zero-height container must return a neutral bucket rather than falsely
        // claiming far-from-bottom on initial mount or compact landscape keyboard squish.
        let unmeasured = HCChatScrollPolicy.bottomBucket(
            contentOffsetY: 0,
            contentHeight: 4_000,
            containerHeight: 0,
            topInset: 100
        )
        #expect(!unmeasured.isWithinReArm)
        #expect(!unmeasured.isFarFromBottom)
        #expect(!unmeasured.isStranded)
    }

    @Test("ScrollGeometry insets match SwiftUI containerSize contract on iPhone navigation bar & home indicator")
    func scrollGeometryWithNonZeroInsetsComputesExactBottomDistance() {
        // Real iPhone 17 Pro Max / 16 Pro ScrollGeometry measurements at the bottom of a 400-row
        // chat: `containerSize.height` (645) already excludes `contentInsets` (top: 122, bottom: 34),
        // so resting at the bottom has `contentOffsetY = contentHeight - containerHeight - topInset`.
        let contentHeight: CGFloat = 86_848
        let containerHeight: CGFloat = 645
        let topInset: CGFloat = 122
        let bottomOffsetY = contentHeight - containerHeight - topInset // 86_081

        let band = HCChatScrollPolicy.visibleVerticalBand(
            contentOffsetY: bottomOffsetY,
            containerHeight: containerHeight,
            topInset: topInset
        )
        #expect(band.top == 86_203)
        #expect(band.bottom == contentHeight)
        #expect(band.distanceFromBottom(contentHeight: contentHeight) == 0)

        let distAtBottom = HCChatScrollPolicy.distanceFromBottom(
            contentOffsetY: bottomOffsetY,
            contentHeight: contentHeight,
            containerHeight: containerHeight,
            topInset: topInset
        )
        #expect(distAtBottom == 0)

        let atBottom = HCChatScrollPolicy.bottomBucket(
            contentOffsetY: bottomOffsetY,
            contentHeight: contentHeight,
            containerHeight: containerHeight,
            topInset: topInset
        )
        #expect(atBottom.isWithinReArm)
        #expect(!atBottom.isFarFromBottom)
        #expect(!atBottom.isStranded)

        // Scrolling 30pt above the bottom leaves re-arm distance without becoming far from bottom.
        let slightlyUp = HCChatScrollPolicy.bottomBucket(
            contentOffsetY: bottomOffsetY - 30,
            contentHeight: contentHeight,
            containerHeight: containerHeight,
            topInset: topInset
        )
        #expect(!slightlyUp.isWithinReArm)
        #expect(!slightlyUp.isFarFromBottom)
        #expect(!slightlyUp.isStranded)

        // Scrolling 120pt above the bottom crosses bottomDetectionThreshold (80pt).
        let scrolledUp = HCChatScrollPolicy.bottomBucket(
            contentOffsetY: bottomOffsetY - 120,
            contentHeight: contentHeight,
            containerHeight: containerHeight,
            topInset: topInset
        )
        #expect(!scrolledUp.isWithinReArm)
        #expect(scrolledUp.isFarFromBottom)
        #expect(!scrolledUp.isStranded)

        // Short thread fitting entirely inside containerHeight while resting at `-topInset`.
        let shortThread = HCChatScrollPolicy.bottomBucket(
            contentOffsetY: -topInset,
            contentHeight: 240,
            containerHeight: containerHeight,
            topInset: topInset
        )
        #expect(shortThread.isWithinReArm)
        #expect(!shortThread.isFarFromBottom)
        #expect(!shortThread.isStranded)

        // Streaming growth at the bottom with non-zero insets must never churn the boolean bucket.
        var growingHeight: CGFloat = 10_000
        var previous = HCChatScrollPolicy.bottomBucket(
            contentOffsetY: growingHeight - containerHeight - topInset,
            contentHeight: growingHeight,
            containerHeight: containerHeight,
            topInset: topInset
        )
        var changes = 0
        for _ in 0..<200 {
            growingHeight += 18
            let next = HCChatScrollPolicy.bottomBucket(
                contentOffsetY: growingHeight - containerHeight - topInset,
                contentHeight: growingHeight,
                containerHeight: containerHeight,
                topInset: topInset
            )
            if next != previous {
                changes += 1
                previous = next
            }
        }
        #expect(changes == 0)
        #expect(previous.isWithinReArm)
        #expect(!previous.isFarFromBottom)
    }

    @Test("Anchor restore tracker verifies upper-viewport alignment across stable content height ticks")
    func anchorRestoreTrackerConvergesThroughHeightExpansion() {
        var tracker = HCChatScrollPolicy.AnchorRestoreTracker(requiredStableTicks: 2)
        // Off-screen initially: nudges .center once to materialize surrounding rows, then forces .top.
        #expect(
            tracker.record(
                isAnchorOnScreen: false, isAnchorAligned: false, hasVisibleRows: true,
                viewportOverlapsContent: true, contentHeight: 38_000, canRetry: true
            ) == .retryCenter
        )
        // Even if the anchor is now visible/aligned right after .center, re-aim cleanly to .top first.
        #expect(
            tracker.record(
                isAnchorOnScreen: true, isAnchorAligned: true, hasVisibleRows: true,
                viewportOverlapsContent: true, contentHeight: 39_500, canRetry: true
            ) == .retryTop
        )
        // Row is peeking at the bottom edge (on screen, NOT aligned): must retry .top, not exit early.
        #expect(
            tracker.record(
                isAnchorOnScreen: true, isAnchorAligned: false, hasVisibleRows: true,
                viewportOverlapsContent: true, contentHeight: 40_100, canRetry: true
            ) == .retryTop
        )
        // Aligned at top on tick 1 -> waits for one more stable tick at unchanged height.
        #expect(
            tracker.record(
                isAnchorOnScreen: true, isAnchorAligned: true, hasVisibleRows: true,
                viewportOverlapsContent: true, contentHeight: 41_200, canRetry: true
            ) == .waitForStability
        )
        // Rows above expanded (contentHeight changed) -> stability count resets until height settles.
        #expect(
            tracker.record(
                isAnchorOnScreen: true, isAnchorAligned: true, hasVisibleRows: true,
                viewportOverlapsContent: true, contentHeight: 41_850, canRetry: true
            ) == .waitForStability
        )
        // Unchanged height + aligned on consecutive tick -> landed!
        #expect(
            tracker.record(
                isAnchorOnScreen: true, isAnchorAligned: true, hasVisibleRows: true,
                viewportOverlapsContent: true, contentHeight: 41_850, canRetry: true
            ) == .landed
        )

        // Manual user scroll aborts immediately.
        var aborted = HCChatScrollPolicy.AnchorRestoreTracker(requiredStableTicks: 2)
        #expect(
            aborted.record(
                isAnchorOnScreen: false, isAnchorAligned: false, hasVisibleRows: true,
                viewportOverlapsContent: true, contentHeight: 40_000, canRetry: true, isUserScrolling: true
            ) == .abortedByUser
        )

        // Exhausted retries keep position when valid rows overlap, or fall back to bottom when stranded.
        var fallback = HCChatScrollPolicy.AnchorRestoreTracker(requiredStableTicks: 2)
        #expect(
            fallback.record(
                isAnchorOnScreen: false, isAnchorAligned: false, hasVisibleRows: true,
                viewportOverlapsContent: true, contentHeight: 40_000, canRetry: false
            ) == .keepPosition
        )
        #expect(
            fallback.record(
                isAnchorOnScreen: false, isAnchorAligned: false, hasVisibleRows: false,
                viewportOverlapsContent: false, contentHeight: 40_000, canRetry: false
            ) == .fallBackToBottom
        )
    }

    @Test("Bottom settle tracker requires consecutive stable ticks at the same content height")
    func bottomSettleTrackerRequiresStableHeight() {
        var tracker = HCChatScrollPolicy.BottomSettleTracker(requiredStableTicks: 2)
        func step(_ dist: CGFloat?, _ height: Int?, _ tail: Bool) -> HCChatScrollPolicy.BottomSettleAction {
            tracker.record(distanceFromBottom: dist, contentHeight: height, tailOnScreen: tail)
        }
        // Before geometry reports, keep scrolling.
        #expect(step(nil, nil, true) == .scrollAgain)
        // First tick at bottom waits one more tick in case LazyVStack expands tall tail rows.
        #expect(step(0, 42_000, true) == .waitForStability)
        // LazyVStack measures a tall tail message: height grows and distance opens up -> scroll again.
        #expect(step(180, 42_180, true) == .scrollAgain)
        // Back at bottom with new height -> tick 1 waits, tick 2 settles.
        #expect(step(4, 42_180, true) == .waitForStability)
        #expect(step(0, 42_180, true) == .settled)
        // Even if distance stays 0, a height change resets stability so expansion is confirmed.
        var growthTracker = HCChatScrollPolicy.BottomSettleTracker(requiredStableTicks: 2)
        func growthStep(_ dist: CGFloat?, _ height: Int?, _ tail: Bool) -> HCChatScrollPolicy.BottomSettleAction {
            growthTracker.record(distanceFromBottom: dist, contentHeight: height, tailOnScreen: tail)
        }
        #expect(growthStep(0, 10_000, true) == .waitForStability)
        #expect(growthStep(0, 10_240, true) == .waitForStability)
        #expect(growthStep(0, 10_240, true) == .settled)
        // Tail not materialized yet never settles.
        #expect(growthStep(0, 10_240, false) == .scrollAgain)
        // Manual user scrolling aborts settling immediately and clears stability count.
        #expect(growthStep(0, 10_240, true) == .waitForStability)
        #expect(
            growthTracker.record(
                distanceFromBottom: 0,
                contentHeight: 10_240,
                tailOnScreen: true,
                isUserScrolling: true
            ) == .abortedByUser
        )
        #expect(growthTracker.stableTicks == 0)
    }

    @Test("Canonical isStranded helper rejects degenerate viewports and detects non-overlapping bands")
    func canonicalIsStranded() {
        #expect(HCChatScrollPolicy.isStranded(visibleTop: 2_000, visibleBottom: 2_800, contentHeight: 2_000))
        #expect(HCChatScrollPolicy.isStranded(visibleTop: -900, visibleBottom: 0, contentHeight: 2_000))
        #expect(!HCChatScrollPolicy.isStranded(visibleTop: 1_900, visibleBottom: 2_700, contentHeight: 2_000))
        // Zero-height or inverted visible band (before container size is measured) is never stranded.
        #expect(!HCChatScrollPolicy.isStranded(visibleTop: 500, visibleBottom: 500, contentHeight: 2_000))
        #expect(!HCChatScrollPolicy.isStranded(visibleTop: 500, visibleBottom: 400, contentHeight: 2_000))
        #expect(!HCChatScrollPolicy.isStranded(visibleTop: 500, visibleBottom: 800, contentHeight: 0))
    }

    @Test("Bottom repin budget allows re-pinning across height growth and converges under oscillating heights")
    func bottomRepinBudgetPreventsFeedbackLoops() {
        var budget = HCChatScrollPolicy.BottomRepinBudget(maxAttemptsPerHeight: 2, maxConsecutiveAttempts: 5)
        func allow(_ height: Int) -> Bool { budget.consumeIfAllowed(contentHeight: height) }
        // Zero height is ignored.
        #expect(!allow(0))
        // Up to 2 attempts at the same height, then blocked.
        #expect(allow(40_000))
        #expect(allow(40_000))
        #expect(!allow(40_000))
        // Height grows as LazyVStack measures more rows -> re-pin allowed again!
        #expect(allow(40_250))
        #expect(allow(40_250))
        #expect(!allow(40_250))
        // 5th total attempt allowed at new height, 6th hits global consecutive cap.
        #expect(allow(40_500))
        #expect(!allow(40_750))
        // Reaching the bottom resets the budget cleanly.
        budget.reset()
        #expect(allow(40_750))

        // Adversarial oscillating heights (40_000 <-> 40_120) still converge strictly at maxConsecutiveAttempts.
        var oscillating = HCChatScrollPolicy.BottomRepinBudget(maxAttemptsPerHeight: 2, maxConsecutiveAttempts: 4)
        func allowOsc(_ height: Int) -> Bool { oscillating.consumeIfAllowed(contentHeight: height) }
        #expect(allowOsc(40_000))
        #expect(allowOsc(40_120))
        #expect(allowOsc(40_000))
        #expect(allowOsc(40_120))
        #expect(!allowOsc(40_000))
        #expect(!allowOsc(40_120))
    }

    @Test("Post-placement stranding check respects trailing non-message content and detects real stranding")
    func postPlacementStrandingCheck() {
        #expect(
            HCChatScrollPolicy.shouldRecoverStrandedAfterPlacement(
                viewportOverlapsContent: false, hasVisibleRows: true, hasMessages: true, isUserScrolling: false
            )
        )
        #expect(
            HCChatScrollPolicy.shouldRecoverStrandedAfterPlacement(
                viewportOverlapsContent: true, hasVisibleRows: false, hasMessages: true, isUserScrolling: false
            )
        )
        // Live streaming reply or error banner filling the viewport at the bottom (`hasVisibleRows == false`,
        // `viewportOverlapsContent == true`) is NOT blank and must not trigger recovery.
        #expect(
            !HCChatScrollPolicy.shouldRecoverStrandedAfterPlacement(
                viewportOverlapsContent: true,
                hasVisibleRows: false,
                hasMessages: true,
                isUserScrolling: false,
                hasTrailingNonMessageContent: true
            )
        )
        #expect(
            !HCChatScrollPolicy.shouldRecoverStrandedAfterPlacement(
                viewportOverlapsContent: nil,
                hasVisibleRows: false,
                hasMessages: true,
                isUserScrolling: false,
                hasTrailingNonMessageContent: true
            )
        )
        // Even with trailing non-message content, a viewport genuinely outside `[0, contentHeight]`
        // (`viewportOverlapsContent == false`) IS stranded and must recover.
        #expect(
            HCChatScrollPolicy.shouldRecoverStrandedAfterPlacement(
                viewportOverlapsContent: false,
                hasVisibleRows: false,
                hasMessages: true,
                isUserScrolling: false,
                hasTrailingNonMessageContent: true
            )
        )
        #expect(
            !HCChatScrollPolicy.shouldRecoverStrandedAfterPlacement(
                viewportOverlapsContent: true, hasVisibleRows: true, hasMessages: true, isUserScrolling: false
            )
        )
        #expect(
            !HCChatScrollPolicy.shouldRecoverStrandedAfterPlacement(
                viewportOverlapsContent: nil, hasVisibleRows: true, hasMessages: true, isUserScrolling: false
            )
        )
        #expect(
            !HCChatScrollPolicy.shouldRecoverStrandedAfterPlacement(
                viewportOverlapsContent: false, hasVisibleRows: false, hasMessages: false, isUserScrolling: false
            )
        )
        #expect(
            !HCChatScrollPolicy.shouldRecoverStrandedAfterPlacement(
                viewportOverlapsContent: false, hasVisibleRows: false, hasMessages: true, isUserScrolling: true
            )
        )
    }

    @Test("resolvePostBottomSettle skips rebuilds when a tall live streaming turn fills the viewport at bottom")
    func postBottomSettleRespectsLiveStreamingAndStrandedGiveUp() {
        // 1. Live streaming reply taller than the viewport while resting at the bottom:
        //    no ChatMessageRow is visible, but viewport overlaps content and trailing content is mounted.
        //    Must NOT rebuild and must keep the jump-to-bottom button hidden.
        var streamingArbitrator = HCChatSurfaceRecoveryArbitrator(maxConsecutiveRebuilds: 2)
        let streamingOutcome = HCChatScrollPolicy.resolvePostBottomSettle(
            viewportOverlapsContent: true,
            hasVisibleRows: false,
            hasMessages: true,
            isUserScrolling: false,
            hasTrailingNonMessageContent: true,
            arbitrator: &streamingArbitrator
        )
        #expect(streamingOutcome == .syncOnly(isStranded: false))
        #expect(streamingArbitrator.consecutiveRebuilds == 0)
        let streamingSync = HCChatScrollPolicy.resolveBottomSync(
            distanceFromBottom: 0,
            isStranded: false,
            currentFollowLatch: HCChatScrollPolicy.FollowLatch(isFollowing: true, ignoresCoastingGesture: true),
            currentIsNearBottom: true,
            isRestoringAnchor: false,
            isUserScrolling: false
        )
        #expect(streamingSync.isWithinReArmOfBottom)
        #expect(!streamingSync.isFarFromBottom)
        #expect(streamingSync.followLatch.isFollowing)
        #expect(
            !HCChatScrollPolicy.shouldShowJumpToBottomButton(
                hasContent: true,
                isWithinReArmOfBottom: streamingSync.isWithinReArmOfBottom,
                isFarFromBottom: streamingSync.isFarFromBottom,
                isFollowingBottom: streamingSync.followLatch.isFollowing,
                isSettlingToBottom: false
            )
        )

        // 2. Genuinely stranded past content end (`viewportOverlapsContent == false`, `distance == 0`):
        //    rebuilds within budget, then gives up with `isStranded: true` so the jump button stays visible.
        var strandedArbitrator = HCChatSurfaceRecoveryArbitrator(maxConsecutiveRebuilds: 2)
        #expect(
            HCChatScrollPolicy.resolvePostBottomSettle(
                viewportOverlapsContent: false,
                hasVisibleRows: false,
                hasMessages: true,
                isUserScrolling: false,
                hasTrailingNonMessageContent: true,
                arbitrator: &strandedArbitrator
            ) == .rebuildAtBottom
        )
        #expect(
            HCChatScrollPolicy.resolvePostBottomSettle(
                viewportOverlapsContent: false,
                hasVisibleRows: false,
                hasMessages: true,
                isUserScrolling: false,
                hasTrailingNonMessageContent: true,
                arbitrator: &strandedArbitrator
            ) == .rebuildAtBottom
        )
        let strandedGiveUp = HCChatScrollPolicy.resolvePostBottomSettle(
            viewportOverlapsContent: false,
            hasVisibleRows: false,
            hasMessages: true,
            isUserScrolling: false,
            hasTrailingNonMessageContent: true,
            arbitrator: &strandedArbitrator
        )
        #expect(strandedGiveUp == .giveUp(isStranded: true))
        let strandedSync = HCChatScrollPolicy.resolveBottomSync(
            distanceFromBottom: 0,
            isStranded: true,
            currentFollowLatch: HCChatScrollPolicy.FollowLatch(isFollowing: false, ignoresCoastingGesture: false),
            currentIsNearBottom: false,
            isRestoringAnchor: false,
            isUserScrolling: false
        )
        #expect(!strandedSync.isWithinReArmOfBottom)
        #expect(strandedSync.isFarFromBottom)
        #expect(!strandedSync.followLatch.isFollowing)
        #expect(!strandedSync.isNearBottom)
        #expect(
            HCChatScrollPolicy.shouldShowJumpToBottomButton(
                hasContent: true,
                isWithinReArmOfBottom: strandedSync.isWithinReArmOfBottom,
                isFarFromBottom: strandedSync.isFarFromBottom,
                isFollowingBottom: strandedSync.followLatch.isFollowing,
                isSettlingToBottom: false
            )
        )

        // 3. Blank rows without trailing content while geometry overlaps content (`viewportOverlapsContent == true`):
        //    rebuilds within budget, then gives up with `isStranded: false` so non-stranded geometry is not lied about.
        var overlappingBlankArbitrator = HCChatSurfaceRecoveryArbitrator(maxConsecutiveRebuilds: 1)
        #expect(
            HCChatScrollPolicy.resolvePostBottomSettle(
                viewportOverlapsContent: true,
                hasVisibleRows: false,
                hasMessages: true,
                isUserScrolling: false,
                hasTrailingNonMessageContent: false,
                arbitrator: &overlappingBlankArbitrator
            ) == .rebuildAtBottom
        )
        #expect(
            HCChatScrollPolicy.resolvePostBottomSettle(
                viewportOverlapsContent: true,
                hasVisibleRows: false,
                hasMessages: true,
                isUserScrolling: false,
                hasTrailingNonMessageContent: false,
                arbitrator: &overlappingBlankArbitrator
            ) == .giveUp(isStranded: false)
        )

        // 4. Foreground verification owning recovery yields immediately without spending rebuilds.
        var verifyingArbitrator = HCChatSurfaceRecoveryArbitrator(maxConsecutiveRebuilds: 2)
        verifyingArbitrator.beginForegroundVerification()
        #expect(
            HCChatScrollPolicy.resolvePostBottomSettle(
                viewportOverlapsContent: false,
                hasVisibleRows: false,
                hasMessages: true,
                isUserScrolling: false,
                hasTrailingNonMessageContent: false,
                arbitrator: &verifyingArbitrator
            ) == .giveUp(isStranded: true)
        )
        #expect(verifyingArbitrator.consecutiveRebuilds == 0)
    }

    @Test("resolveBottomSync never treats a stranded zero-distance viewport as within re-arm")
    func resolveBottomSyncGuardsStrandedAndUserScroll() {
        let detached = HCChatScrollPolicy.FollowLatch(isFollowing: false, ignoresCoastingGesture: false)

        // Stranded with distance == 0 while previously following: forces jump button eligible.
        let strandedWhileFollowing = HCChatScrollPolicy.resolveBottomSync(
            distanceFromBottom: 0,
            isStranded: true,
            currentFollowLatch: HCChatScrollPolicy.FollowLatch(isFollowing: true, ignoresCoastingGesture: true),
            currentIsNearBottom: true,
            isRestoringAnchor: false,
            isUserScrolling: false
        )
        #expect(!strandedWhileFollowing.isWithinReArmOfBottom)
        #expect(strandedWhileFollowing.isFarFromBottom)
        #expect(
            HCChatScrollPolicy.shouldShowJumpToBottomButton(
                hasContent: true,
                isWithinReArmOfBottom: strandedWhileFollowing.isWithinReArmOfBottom,
                isFarFromBottom: strandedWhileFollowing.isFarFromBottom,
                isFollowingBottom: strandedWhileFollowing.followLatch.isFollowing,
                isSettlingToBottom: false
            )
        )

        // Healthy landing at bottom re-arms following and clears unseen indicator.
        let healthy = HCChatScrollPolicy.resolveBottomSync(
            distanceFromBottom: 6,
            isStranded: false,
            currentFollowLatch: detached,
            currentIsNearBottom: false,
            isRestoringAnchor: false,
            isUserScrolling: false
        )
        #expect(healthy.isWithinReArmOfBottom)
        #expect(!healthy.isFarFromBottom)
        #expect(healthy.followLatch.isFollowing)
        #expect(healthy.isNearBottom)
        #expect(healthy.clearsUnseenBottomContent)

        // User scrolling or anchor restoration at distance == 0 must not re-arm follow.
        let duringAnchor = HCChatScrollPolicy.resolveBottomSync(
            distanceFromBottom: 0,
            isStranded: false,
            currentFollowLatch: detached,
            currentIsNearBottom: false,
            isRestoringAnchor: true,
            isUserScrolling: false
        )
        #expect(!duringAnchor.followLatch.isFollowing)
        #expect(!duringAnchor.isNearBottom)

        let duringUserScroll = HCChatScrollPolicy.resolveBottomSync(
            distanceFromBottom: 0,
            isStranded: false,
            currentFollowLatch: detached,
            currentIsNearBottom: false,
            isRestoringAnchor: false,
            isUserScrolling: true
        )
        #expect(!duringUserScroll.followLatch.isFollowing)
        #expect(!duringUserScroll.isNearBottom)
    }

    @Test("resolvePostSearchJump retries target center only when stranded and respects trailing content")
    func postSearchJumpPreservesSearchIntent() {
        #expect(
            HCChatScrollPolicy.resolvePostSearchJump(
                viewportOverlapsContent: true,
                hasVisibleRows: true,
                hasMessages: true,
                isUserScrolling: false,
                hasTrailingNonMessageContent: false
            ) == .keepPosition
        )
        // Landing over a tall live streaming turn does not retry or lose position.
        #expect(
            HCChatScrollPolicy.resolvePostSearchJump(
                viewportOverlapsContent: true,
                hasVisibleRows: false,
                hasMessages: true,
                isUserScrolling: false,
                hasTrailingNonMessageContent: true
            ) == .keepPosition
        )
        // Unmaterialized blank landing without trailing content retries the searched message once.
        #expect(
            HCChatScrollPolicy.resolvePostSearchJump(
                viewportOverlapsContent: true,
                hasVisibleRows: false,
                hasMessages: true,
                isUserScrolling: false,
                hasTrailingNonMessageContent: false
            ) == .retryTargetCenter
        )
        // Stranded past content end retries the searched message even during live streaming.
        #expect(
            HCChatScrollPolicy.resolvePostSearchJump(
                viewportOverlapsContent: false,
                hasVisibleRows: false,
                hasMessages: true,
                isUserScrolling: false,
                hasTrailingNonMessageContent: true
            ) == .retryTargetCenter
        )
        // User manual scrolling always wins.
        #expect(
            HCChatScrollPolicy.resolvePostSearchJump(
                viewportOverlapsContent: false,
                hasVisibleRows: false,
                hasMessages: true,
                isUserScrolling: true,
                hasTrailingNonMessageContent: false
            ) == .keepPosition
        )
    }

    @Test("Post-settle stranded recovery bounds rebuilds instead of recursing into bottom settle")
    func arbitratorPostSettleStrandedRecoveryIsBounded() {
        var arbitrator = HCChatSurfaceRecoveryArbitrator(maxConsecutiveRebuilds: 2)

        // Works even outside the foreground recovery window when settle exhausted while stranded.
        #expect(arbitrator.resolveStrandedAfterBottomSettle() == .rebuildAtBottom)
        #expect(arbitrator.consecutiveRebuilds == 1)
        #expect(arbitrator.resolveStrandedAfterBottomSettle() == .rebuildAtBottom)
        #expect(arbitrator.consecutiveRebuilds == 2)
        // Budget exhausted -> give up rather than re-entering bottom settle in an infinite loop.
        #expect(arbitrator.resolveStrandedAfterBottomSettle() == .giveUp)
        #expect(arbitrator.consecutiveRebuilds == 2)

        // Shares budget with foreground rebuilds and resets once the viewport becomes visible.
        arbitrator.markViewportVisible()
        #expect(arbitrator.consecutiveRebuilds == 0)
        #expect(arbitrator.beginForegroundBottomRebuild() == true)
        #expect(arbitrator.resolveStrandedAfterBottomSettle() == .rebuildAtBottom)
        #expect(arbitrator.resolveStrandedAfterBottomSettle() == .giveUp)
    }

    @Test("Anchor persistence only targets the session currently mounted on the scroll surface")
    func anchorPersistenceTargetRequiresMatchingMountedSurface() {
        #expect(
            HCChatScrollPolicy.anchorPersistenceTarget(
                mountedSurfaceSessionKey: "ws:1#s1", activeSessionKey: "ws:1#s1"
            ) == "ws:1#s1"
        )
        #expect(
            HCChatScrollPolicy.anchorPersistenceTarget(
                mountedSurfaceSessionKey: "ws:1#s1", activeSessionKey: "ws:1#s2"
            ) == nil
        )
        #expect(
            HCChatScrollPolicy.anchorPersistenceTarget(
                mountedSurfaceSessionKey: nil, activeSessionKey: "ws:1#s1"
            ) == nil
        )
    }

    @Test("Final grace-tick sample after .scrollAgain completes on landing and recovers on miss")
    func finalBottomSettleSampleResolutionAndTrackerContract() {
        // Direct policy mapping across all BottomSettleAction cases.
        #expect(HCChatScrollPolicy.resolveFinalBottomSettleSample(.abortedByUser) == .abortByUser)
        #expect(HCChatScrollPolicy.resolveFinalBottomSettleSample(.settled) == .completeSettled)
        #expect(HCChatScrollPolicy.resolveFinalBottomSettleSample(.waitForStability) == .completeSettled)
        #expect(HCChatScrollPolicy.resolveFinalBottomSettleSample(.scrollAgain) == .runPostSettleRecovery)

        // End-to-end contract with BottomSettleTracker(requiredStableTicks: 2):
        // `.scrollAgain` resets `stableTicks` to 0, so one grace-tick landing produces
        // `.waitForStability` (NOT `.settled`), which resolves to `.completeSettled`.
        var tracker = HCChatScrollPolicy.BottomSettleTracker(requiredStableTicks: 2)
        #expect(
            tracker.record(distanceFromBottom: 240, contentHeight: 42_000, tailOnScreen: false) == .scrollAgain
        )
        #expect(tracker.stableTicks == 0)
        let graceLanding = tracker.record(distanceFromBottom: 0, contentHeight: 42_000, tailOnScreen: true)
        #expect(graceLanding == .waitForStability)
        #expect(tracker.stableTicks == 1)
        #expect(HCChatScrollPolicy.resolveFinalBottomSettleSample(graceLanding) == .completeSettled)

        // Even if LazyVStack height grows on the grace tick, landing on the visible tail still
        // returns `.waitForStability` (`stableTicks == 1`) and completes without surface recovery;
        // if height growth pushes distance past `followReArmThreshold`, it returns `.scrollAgain`.
        var growingTracker = HCChatScrollPolicy.BottomSettleTracker(requiredStableTicks: 2)
        #expect(
            growingTracker.record(distanceFromBottom: 240, contentHeight: 42_000, tailOnScreen: false) == .scrollAgain
        )
        let graceGrowthLanding = growingTracker.record(distanceFromBottom: 12, contentHeight: 43_500, tailOnScreen: true)
        #expect(graceGrowthLanding == .waitForStability)
        #expect(HCChatScrollPolicy.resolveFinalBottomSettleSample(graceGrowthLanding) == .completeSettled)

        let graceGrowthDrift = growingTracker.record(
            distanceFromBottom: HCChatScrollPolicy.followReArmThreshold + 10,
            contentHeight: 45_000,
            tailOnScreen: true
        )
        #expect(graceGrowthDrift == .scrollAgain)
        #expect(HCChatScrollPolicy.resolveFinalBottomSettleSample(graceGrowthDrift) == .runPostSettleRecovery)

        // If `requiredStableTicks == 1`, the single grace-tick landing produces `.settled` and also completes.
        var singleTickTracker = HCChatScrollPolicy.BottomSettleTracker(requiredStableTicks: 1)
        #expect(
            singleTickTracker.record(distanceFromBottom: 240, contentHeight: 42_000, tailOnScreen: false) == .scrollAgain
        )
        let singleTickLanding = singleTickTracker.record(distanceFromBottom: 0, contentHeight: 42_000, tailOnScreen: true)
        #expect(singleTickLanding == .settled)
        #expect(HCChatScrollPolicy.resolveFinalBottomSettleSample(singleTickLanding) == .completeSettled)

        // If the grace tick still misses the tail (e.g. stranded with tailOnScreen == false),
        // the tracker returns `.scrollAgain` and delegates to post-settle recovery.
        var strandedTracker = HCChatScrollPolicy.BottomSettleTracker(requiredStableTicks: 2)
        #expect(
            strandedTracker.record(distanceFromBottom: 0, contentHeight: 42_000, tailOnScreen: false) == .scrollAgain
        )
        let graceMiss = strandedTracker.record(distanceFromBottom: 0, contentHeight: 42_000, tailOnScreen: false)
        #expect(graceMiss == .scrollAgain)
        #expect(HCChatScrollPolicy.resolveFinalBottomSettleSample(graceMiss) == .runPostSettleRecovery)

        // Manual user scroll during the grace tick aborts without touching recovery.
        let graceUserScroll = strandedTracker.record(
            distanceFromBottom: 0,
            contentHeight: 42_000,
            tailOnScreen: false,
            isUserScrolling: true
        )
        #expect(graceUserScroll == .abortedByUser)
        #expect(HCChatScrollPolicy.resolveFinalBottomSettleSample(graceUserScroll) == .abortByUser)
    }
}
