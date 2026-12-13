import CoreGraphics
import Foundation
import Testing
import HappyClawKit
@testable import HappyClawFeatures

/// Opening a long session must not lay out its whole history (TestFlight build 229 freezes):
/// the collection list holds the render window's tail, and its first layout starts at the bottom.
struct ChatCollectionOpenCostTests {
    private struct Row: Identifiable, Equatable {
        let id: String
    }

    private static func rows(_ count: Int) -> [Row] { (0..<count).map { Row(id: "m\($0)") } }

    @Test func longSessionOpensOnItsNewestPage() {
        let timeline = Self.rows(1_500)
        var window = ChatRenderWindow()
        window.anchor(timeline, sessionKey: "s")
        let open = ChatCollectionTimelineWindow(timeline: timeline, window: window, sessionKey: "s", including: nil)
        #expect(open.rendered.count == ChatRenderWindow.pageSize)
        #expect(open.rendered.last?.id == "m1499")
        #expect(open.hiddenCount == 1_500 - ChatRenderWindow.pageSize)
        // Rows above the window keep the "load older" row even when the server has nothing more.
        #expect(open.hasOlderRows(serverHasMore: false))

        // Reaching the top releases one local page, nothing else.
        window.revealOlder(timeline, sessionKey: "s")
        let next = ChatCollectionTimelineWindow(timeline: timeline, window: window, sessionKey: "s", including: nil)
        #expect(next.rendered.count == 2 * ChatRenderWindow.pageSize)
    }

    @Test func shortSessionShowsEverythingAndAsksTheServerOnly() {
        let timeline = Self.rows(12)
        let open = ChatCollectionTimelineWindow(timeline: timeline, window: ChatRenderWindow(), sessionKey: "s", including: nil)
        #expect(open.rendered.count == 12)
        #expect(open.hiddenCount == 0)
        #expect(!open.hasOlderRows(serverHasMore: false))
        #expect(open.hasOlderRows(serverHasMore: true))
    }

    @Test func jumpTargetIsInsideTheWindow() {
        let timeline = Self.rows(600)
        let open = ChatCollectionTimelineWindow(timeline: timeline, window: ChatRenderWindow(), sessionKey: "s", including: "m100")
        #expect(open.rendered.contains { $0.id == "m100" })
    }

    @Test func freshRowSetIsASessionSwitchNotAnAppend() {
        let old: [ChatCollectionItemID] = [.loadOlder, .message("a"), .message("b")]
        #expect(ChatCollectionSnapshotLanding.isFreshRowSet(old: [], new: [.message("a")]))
        #expect(ChatCollectionSnapshotLanding.isFreshRowSet(old: old, new: [.loadOlder, .message("x"), .message("y")]))
        #expect(!ChatCollectionSnapshotLanding.isFreshRowSet(old: old, new: [.message("a"), .message("b"), .message("c")]))
        #expect(!ChatCollectionSnapshotLanding.isFreshRowSet(old: old, new: [.messagePart("b", 1), .message("b")]))
    }

    @Test func freshListStartsItsFirstLayoutAtTheEstimatedBottom() {
        let geometry = ChatCollectionGeometry(contentOffsetY: -100, contentHeight: 0, boundsHeight: 800, insetTop: 100, insetBottom: 80)
        let rows = 41
        let start = ChatCollectionSnapshotLanding.freshBottomOffset(isFollowing: true, isFresh: true, rowCount: rows, geometry: geometry)
        let height = ChatCollectionMetrics.topPadding + CGFloat(rows) * ChatCollectionMetrics.estimatedRowHeight
            + CGFloat(rows - 1) * ChatCollectionMetrics.rowSpacing + ChatCollectionMetrics.bottomClearance
        #expect(start == height + 80 - 800)
        // A reader up in the history, an append, or a list without a size keeps its offset.
        #expect(ChatCollectionSnapshotLanding.freshBottomOffset(isFollowing: false, isFresh: true, rowCount: rows, geometry: geometry) == nil)
        #expect(ChatCollectionSnapshotLanding.freshBottomOffset(isFollowing: true, isFresh: false, rowCount: rows, geometry: geometry) == nil)
        var unsized = geometry
        unsized.boundsHeight = 0
        #expect(ChatCollectionSnapshotLanding.freshBottomOffset(isFollowing: true, isFresh: true, rowCount: rows, geometry: unsized) == nil)
        // Short content stays at the top.
        #expect(ChatCollectionSnapshotLanding.freshBottomOffset(isFollowing: true, isFresh: true, rowCount: 1, geometry: geometry) == -100)
    }

    /// Every row whose estimated frame reaches into the viewport is measured: at 160 pt the list
    /// measured five or six long parts (about a screen each) to fill the one screen it showed.
    @Test func estimateIsNotFarBelowAPartOfALongReply() {
        let viewport: CGFloat = 800
        let rowsMeasuredToFill = Int((viewport / (ChatCollectionMetrics.estimatedRowHeight + ChatCollectionMetrics.rowSpacing)).rounded(.up))
        #expect(rowsMeasuredToFill <= 3)
    }
}
