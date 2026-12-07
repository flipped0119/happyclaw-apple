import CoreGraphics
import Testing
@testable import HappyClawCore

/// Regression: after the app went to the background and came back, the chat showed a blank
/// message area until the user scrolled by hand. The view now rebuilds and re-settles the list
/// after a real background trip, and re-anchors any viewport that shows none of the content.
@Suite("Chat scroll recovery (background resume & session switch)")
struct ChatScrollRecoveryTests {
    @Test("Returning from the background rebuilds the list at the bottom only for a follower")
    func foregroundRecovery() {
        #expect(
            HCChatScrollPolicy.resolveForegroundRecovery(
                hasMessages: true, didEnterBackground: true, isFollowingBottom: true
            ) == .rebuildAtBottom
        )
        // A reader who scrolled up keeps the reading position.
        #expect(
            HCChatScrollPolicy.resolveForegroundRecovery(
                hasMessages: true, didEnterBackground: true, isFollowingBottom: false
            ) == .none
        )
        // `.inactive` alone (banner, Control Centre, app-switcher peek) never rebuilds.
        #expect(
            HCChatScrollPolicy.resolveForegroundRecovery(
                hasMessages: true, didEnterBackground: false, isFollowingBottom: true
            ) == .none
        )
        #expect(
            HCChatScrollPolicy.resolveForegroundRecovery(
                hasMessages: false, didEnterBackground: true, isFollowingBottom: true
            ) == .none
        )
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

    @Test("Jump-to-bottom button is suppressed while an initial or recovery bottom landing is settling")
    func jumpToBottomSuppressedWhileSettling() {
        #expect(
            !HCChatScrollPolicy.shouldShowJumpToBottomButton(
                hasContent: true, isFarFromBottom: true, isFollowingBottom: true, isSettlingToBottom: true
            )
        )
        #expect(
            HCChatScrollPolicy.shouldShowJumpToBottomButton(
                hasContent: true, isFarFromBottom: true, isFollowingBottom: true, isSettlingToBottom: false
            )
        )
        #expect(
            HCChatScrollPolicy.shouldShowJumpToBottomButton(
                hasContent: true, isFarFromBottom: false, isFollowingBottom: false, isSettlingToBottom: false
            )
        )
        #expect(
            !HCChatScrollPolicy.shouldShowJumpToBottomButton(
                hasContent: false, isFarFromBottom: true, isFollowingBottom: false, isSettlingToBottom: false
            )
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
    }

    @Test("Bottom repin budget allows re-pinning across height growth but caps loops")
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
    }
}
