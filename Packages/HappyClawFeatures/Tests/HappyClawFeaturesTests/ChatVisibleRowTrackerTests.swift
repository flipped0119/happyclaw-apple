import CoreGraphics
import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import Testing

@Suite("ChatVisibleRowTracker blank-viewport & anchor accuracy")
@MainActor
struct ChatVisibleRowTrackerTests {
    private func makeMessages(_ ids: [String]) -> [ChatMessage] {
        ids.map { id in
            ChatMessage(
                id: id,
                chatJid: "ws:test",
                sender: "assistant",
                senderName: "HappyClaw",
                content: "Message \(id)",
                timestamp: "2026-12-07T00:00:00Z",
                isFromMe: false
            )
        }
    }

    @Test("Stale off-screen visibleIds do not report hasVisibleRows == true")
    func staleOffScreenRowsDoNotMaskBlankViewport() {
        let tracker = ChatVisibleRowTracker()
        tracker.setViewport(top: 2_000, bottom: 2_800, contentHeight: 3_000)

        // Row strictly above viewport.
        tracker.setVisible("m-above", true)
        tracker.setExtent("m-above", minY: 100, maxY: 240)
        // Row strictly below viewport.
        tracker.setVisible("m-below", true)
        tracker.setExtent("m-below", minY: 2_900, maxY: 3_000)

        #expect(!tracker.isOnScreen("m-above"))
        #expect(!tracker.isOnScreen("m-below"))
        #expect(!tracker.hasVisibleRows)

        // Adding a row that genuinely intersects the viewport flips hasVisibleRows to true.
        tracker.setVisible("m-on", true)
        tracker.setExtent("m-on", minY: 2_100, maxY: 2_260)
        #expect(tracker.isOnScreen("m-on"))
        #expect(tracker.hasVisibleRows)
    }

    @Test("topVisibleId skips rows below viewport and returns nil when all measured rows are off screen")
    func topVisibleIdSkipsOffScreenRows() {
        let messages = makeMessages(["m-1", "m-2", "m-3"])
        let tracker = ChatVisibleRowTracker()
        tracker.setViewport(top: 1_000, bottom: 1_800, contentHeight: 3_000)

        tracker.setVisible("m-1", true)
        tracker.setExtent("m-1", minY: 100, maxY: 300) // above
        tracker.setVisible("m-2", true)
        tracker.setExtent("m-2", minY: 1_900, maxY: 2_050) // below

        // All measured visible rows are outside the viewport: must return nil, not fall back to m-1.
        #expect(tracker.topVisibleId(in: messages) == nil)

        // Once m-3 is inside the viewport, topVisibleId returns m-3.
        tracker.setVisible("m-3", true)
        tracker.setExtent("m-3", minY: 1_050, maxY: 1_200)
        #expect(tracker.topVisibleId(in: messages) == "m-3")
    }

    @Test("topVisibleId falls back to first visible row when extents have not been measured yet")
    func topVisibleIdFallsBackBeforeExtentsMeasured() {
        let messages = makeMessages(["m-1", "m-2"])
        let tracker = ChatVisibleRowTracker()
        tracker.setViewport(top: 0, bottom: 800, contentHeight: 1_600)
        tracker.setVisible("m-2", true)

        #expect(tracker.hasVisibleRows)
        #expect(tracker.topVisibleId(in: messages) == "m-2")
    }

    @Test("topVisibleId returns unmeasured visible row even when another visible row is measured off screen")
    func topVisibleIdKeepsUnmeasuredRowAlongsideStaleMeasuredRow() {
        let messages = makeMessages(["m-stale", "m-unmeasured"])
        let tracker = ChatVisibleRowTracker()
        tracker.setViewport(top: 1_000, bottom: 1_800, contentHeight: 3_000)

        // Stale row above viewport has an extent; newly materialized row has no extent yet.
        tracker.setVisible("m-stale", true)
        tracker.setExtent("m-stale", minY: 100, maxY: 250)
        tracker.setVisible("m-unmeasured", true)

        #expect(tracker.hasVisibleRows)
        #expect(tracker.topVisibleId(in: messages) == "m-unmeasured")
    }

    @Test("reset clears visible ids, extents, viewport, and content height")
    func resetClearsAllTrackedState() {
        let tracker = ChatVisibleRowTracker()
        tracker.setViewport(top: 0, bottom: 800, contentHeight: 2_000)
        tracker.setVisible("m-1", true)
        tracker.setExtent("m-1", minY: 100, maxY: 200)

        tracker.reset()

        #expect(!tracker.hasVisibleRows)
        #expect(tracker.distanceFromBottom == nil)
        #expect(tracker.measuredContentHeight == nil)
        #expect(tracker.viewportOverlapsContent == nil)
    }

    @Test("measuredContentHeight reflects rounded contentHeight updates")
    func measuredContentHeightTracksLayoutChanges() {
        let tracker = ChatVisibleRowTracker()
        #expect(tracker.measuredContentHeight == nil)

        tracker.setViewport(top: 1_200, bottom: 2_000, contentHeight: 2_000.4)
        #expect(tracker.measuredContentHeight == 2_000)

        tracker.setViewport(top: 1_200, bottom: 2_000, contentHeight: 2_240.6)
        #expect(tracker.measuredContentHeight == 2_241)
    }

    @Test("isAnchorAligned accepts rows in the upper viewport or clamped at bottom, and rejects lower-half rows")
    func isAnchorAlignedChecksViewportPositionAndBottomClamp() {
        let tracker = ChatVisibleRowTracker()
        tracker.setViewport(top: 1_000, bottom: 1_800, contentHeight: 4_000)

        tracker.setVisible("top-row", true)
        tracker.setExtent("top-row", minY: 990, maxY: 1_180)
        #expect(tracker.isAnchorAligned("top-row"))

        tracker.setVisible("lower-row", true)
        tracker.setExtent("lower-row", minY: 1_550, maxY: 1_750)
        #expect(tracker.isOnScreen("lower-row"))
        #expect(!tracker.isAnchorAligned("lower-row"))

        tracker.setVisible("offscreen-row", true)
        tracker.setExtent("offscreen-row", minY: 200, maxY: 350)
        #expect(!tracker.isAnchorAligned("offscreen-row"))

        // When scrolled to the bottom, a row near the tail cannot scroll higher -> aligned.
        tracker.setViewport(top: 3_200, bottom: 4_000, contentHeight: 4_000)
        tracker.setVisible("near-bottom-row", true)
        tracker.setExtent("near-bottom-row", minY: 3_700, maxY: 3_900)
        #expect(tracker.isAnchorAligned("near-bottom-row"))
    }

    @Test("Tracker fed by visibleVerticalBand settles cleanly at the bottom under iPhone top/bottom insets")
    func trackerSettlesAtBottomWithIPhoneScrollInsets() {
        let tracker = ChatVisibleRowTracker()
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
        #expect(band.bottom == 86_848)
        #expect(band.distanceFromBottom(contentHeight: contentHeight) == 0)
        tracker.setViewport(top: band.top, bottom: band.bottom, contentHeight: contentHeight)

        // Tail message sits just above the 28pt bottom anchor; previously `bottom` was truncated
        // by `topInset` (86_726), which falsely reported `distanceFromBottom == 122` and marked the
        // tail row off-screen.
        tracker.setVisible("demo-long-399", true)
        tracker.setExtent("demo-long-399", minY: 86_740, maxY: 86_820)

        #expect(tracker.distanceFromBottom == 0)
        #expect(tracker.viewportOverlapsContent == true)
        #expect(tracker.isOnScreen("demo-long-399"))
        #expect(tracker.hasVisibleRows)
        #expect(
            HCChatScrollPolicy.isBottomSettleComplete(
                distanceFromBottom: tracker.distanceFromBottom,
                hasVisibleRows: tracker.hasVisibleRows,
                viewportOverlapsContent: tracker.viewportOverlapsContent,
                hasTrailingNonMessageContent: false,
                isLastMessageOnScreen: tracker.isOnScreen("demo-long-399")
            )
        )
    }

    @Test("Tracker stranded past content end reports zero distance without settling or hiding recovery")
    func trackerStrandedPastEndTriggersPostPlacementRecovery() {
        let tracker = ChatVisibleRowTracker()
        let contentHeight: CGFloat = 86_848
        let containerHeight: CGFloat = 645
        let topInset: CGFloat = 122

        let band = HCChatScrollPolicy.visibleVerticalBand(
            contentOffsetY: 90_000,
            containerHeight: containerHeight,
            topInset: topInset
        )
        tracker.setViewport(top: band.top, bottom: band.bottom, contentHeight: contentHeight)
        tracker.setVisible("demo-long-399", true)
        tracker.setExtent("demo-long-399", minY: 86_740, maxY: 86_820)

        #expect(tracker.distanceFromBottom == 0)
        #expect(tracker.viewportOverlapsContent == false)
        #expect(!tracker.hasVisibleRows)
        #expect(
            !HCChatScrollPolicy.isBottomSettleComplete(
                distanceFromBottom: tracker.distanceFromBottom,
                hasVisibleRows: tracker.hasVisibleRows,
                viewportOverlapsContent: tracker.viewportOverlapsContent,
                hasTrailingNonMessageContent: false,
                isLastMessageOnScreen: tracker.isOnScreen("demo-long-399")
            )
        )
        #expect(
            HCChatScrollPolicy.shouldRecoverStrandedAfterPlacement(
                viewportOverlapsContent: tracker.viewportOverlapsContent,
                hasVisibleRows: tracker.hasVisibleRows,
                hasMessages: true,
                isUserScrolling: false
            )
        )
    }

    @Test("Tall live streaming turn filling bottom viewport does not trigger post-settle rebuild or jump button")
    func tallLiveStreamingTurnAtBottomSkipsStrandedRecovery() {
        let tracker = ChatVisibleRowTracker()
        let contentHeight: CGFloat = 86_848
        let containerHeight: CGFloat = 645
        let topInset: CGFloat = 122
        let bottomOffsetY = contentHeight - containerHeight - topInset // 86_081

        let band = HCChatScrollPolicy.visibleVerticalBand(
            contentOffsetY: bottomOffsetY,
            containerHeight: containerHeight,
            topInset: topInset
        )
        tracker.setViewport(top: band.top, bottom: band.bottom, contentHeight: contentHeight)
        // Last ChatMessageRow sits strictly above the tall StreamingTurnRow filling the viewport.
        tracker.setVisible("demo-long-399", true)
        tracker.setExtent("demo-long-399", minY: 85_000, maxY: 85_120)

        #expect(tracker.distanceFromBottom == 0)
        #expect(tracker.viewportOverlapsContent == true)
        #expect(!tracker.hasVisibleRows)

        var arbitrator = HCChatSurfaceRecoveryArbitrator(maxConsecutiveRebuilds: 2)
        let outcome = HCChatScrollPolicy.resolvePostBottomSettle(
            viewportOverlapsContent: tracker.viewportOverlapsContent,
            hasVisibleRows: tracker.hasVisibleRows,
            hasMessages: true,
            isUserScrolling: false,
            hasTrailingNonMessageContent: true,
            arbitrator: &arbitrator
        )
        #expect(outcome == .syncOnly(isStranded: false))
        #expect(arbitrator.consecutiveRebuilds == 0)

        let sync = HCChatScrollPolicy.resolveBottomSync(
            distanceFromBottom: tracker.distanceFromBottom,
            isStranded: tracker.viewportOverlapsContent == false,
            currentFollowLatch: HCChatScrollPolicy.FollowLatch(isFollowing: true, ignoresCoastingGesture: true),
            currentIsNearBottom: true,
            isRestoringAnchor: false,
            isUserScrolling: false
        )
        #expect(sync.isWithinReArmOfBottom)
        #expect(!sync.isFarFromBottom)
        #expect(
            !HCChatScrollPolicy.shouldShowJumpToBottomButton(
                hasContent: true,
                isWithinReArmOfBottom: sync.isWithinReArmOfBottom,
                isFarFromBottom: sync.isFarFromBottom,
                isFollowingBottom: sync.followLatch.isFollowing,
                isSettlingToBottom: false
            )
        )
    }

    @Test("Out-of-bounds LazyVStack row extent beyond contentHeight does not reject visible rows or trigger rebuild loops")
    func outOfBoundsLazyVStackExtentDoesNotRejectVisibleRows() {
        let messages = makeMessages(["demo-long-399", "demo-resume-1", "demo-resume-2"])
        let tracker = ChatVisibleRowTracker()
        // Mirrors the iPad post-AppLock-unlock LazyVStack measurement pass where contentHeight
        // settles at 33_568 with viewport at the bottom, onScrollVisibilityChange confirms the
        // tail rows are visible, and onGeometryChange delivers an unplaced frame past contentHeight.
        tracker.setViewport(top: 32_629, bottom: 33_568, contentHeight: 33_568)
        tracker.setVisible("demo-long-399", true)
        tracker.setVisible("demo-resume-1", true)
        tracker.setVisible("demo-resume-2", true)
        tracker.setExtent("demo-long-399", minY: 35_532, maxY: 35_777)
        tracker.setExtent("demo-resume-1", minY: 35_624.25, maxY: 35_685.75)
        tracker.setExtent("demo-resume-2", minY: 35_624.25, maxY: 35_685.75)

        #expect(tracker.distanceFromBottom == 0)
        #expect(tracker.viewportOverlapsContent == true)
        #expect(tracker.isOnScreen("demo-resume-2"))
        #expect(tracker.hasVisibleRows)
        #expect(tracker.topVisibleId(in: messages) == "demo-long-399")
        #expect(!tracker.isAnchorAligned("demo-resume-2"))
        #expect(
            HCChatScrollPolicy.isBottomSettleComplete(
                distanceFromBottom: tracker.distanceFromBottom,
                hasVisibleRows: tracker.hasVisibleRows,
                viewportOverlapsContent: tracker.viewportOverlapsContent,
                hasTrailingNonMessageContent: false,
                isLastMessageOnScreen: tracker.isOnScreen("demo-resume-2")
            )
        )

        // Boundary: extent starting exactly at contentHeight or ending at/below 0 is out of bounds.
        tracker.setVisible("at-end", true)
        tracker.setExtent("at-end", minY: 33_568, maxY: 33_620)
        #expect(tracker.isOnScreen("at-end"))

        tracker.setVisible("at-zero", true)
        tracker.setExtent("at-zero", minY: -60, maxY: 0)
        #expect(tracker.isOnScreen("at-zero"))

        tracker.setVisible("negative", true)
        tracker.setExtent("negative", minY: -120, maxY: -40)
        #expect(tracker.isOnScreen("negative"))

        // When contentHeight is 0 (unmeasured), extents are still compared against viewport.
        let unmeasuredHeightTracker = ChatVisibleRowTracker()
        unmeasuredHeightTracker.setViewport(top: 100, bottom: 500, contentHeight: 0)
        unmeasuredHeightTracker.setVisible("off-row", true)
        unmeasuredHeightTracker.setExtent("off-row", minY: 600, maxY: 700)
        #expect(!unmeasuredHeightTracker.isOnScreen("off-row"))

        // When the viewport itself is stranded past contentHeight, out-of-bounds extents must
        // still report not on screen and not anchor-aligned so stranded recovery stays active.
        tracker.setViewport(top: 35_500, bottom: 36_400, contentHeight: 33_568)
        #expect(tracker.viewportOverlapsContent == false)
        #expect(!tracker.isOnScreen("demo-resume-2"))
        #expect(!tracker.isAnchorAligned("demo-resume-2"))
        #expect(!tracker.hasVisibleRows)
    }
}
