import CoreGraphics
import Foundation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

/// A collection view stand-in that lays out rows by item id, split replies included, and answers
/// the scroll engine the way `ChatMessageCollectionView` does (`ChatCollectionMessageFrames`).
@MainActor
private final class SplitRowsSurface: ChatCollectionSurface {
    var geometry: ChatCollectionGeometry
    var rows: [(id: ChatCollectionItemID, frame: CGRect)] = []
    var offsets: [CGFloat] = []
    var suppressesLayoutCorrections = false

    init() {
        geometry = ChatCollectionGeometry(contentOffsetY: -100, contentHeight: 0, boundsHeight: 800, insetTop: 100, insetBottom: 0)
    }

    /// Whole messages of 200 pt, split ones as `parts` rows of 900 pt, 16 pt apart from y = 10.
    func lay(_ layout: [(id: String, parts: Int)]) {
        var y: CGFloat = 10
        for item in layout {
            for part in 0..<item.parts {
                let height: CGFloat = item.parts > 1 ? 900 : 200
                rows.append((.row(ofMessage: item.id, part: part), CGRect(x: 0, y: y, width: 320, height: height)))
                y += height + 16
            }
        }
        geometry.contentHeight = y - 16 + 44
    }

    func rowFrame(_ id: ChatCollectionItemID) -> CGRect? { rows.first { $0.id == id }?.frame }

    var visibleMessageFrames: [(id: String, frame: CGRect)] {
        let top = geometry.contentOffsetY, bottom = top + geometry.boundsHeight
        return ChatCollectionMessageFrames.union(rows.filter { $0.frame.maxY > top && $0.frame.minY < bottom })
    }

    func frame(ofMessage id: String) -> CGRect? {
        let parts = ChatCollectionMessageFrames.rowParts(rows.map(\.id))
        return ChatCollectionMessageFrames.frame(ofMessage: id, parts: parts[id] ?? []) { rowFrame($0) }
    }

    func frame(ofMessage id: String, part: Int) -> CGRect? {
        rowFrame(.row(ofMessage: id, part: part)) ?? frame(ofMessage: id)
    }

    func setContentOffsetY(_ offsetY: CGFloat, animated: Bool) {
        offsets.append(offsetY)
        geometry.contentOffsetY = offsetY
    }

    func layoutNow() {}
    func reloadAll() {}

    /// Puts the viewport so only `row` is inside the unobscured band.
    func show(only row: ChatCollectionItemID) {
        guard let frame = rowFrame(row) else { return }
        geometry.contentOffsetY = frame.minY - geometry.insetTop + 50
    }
}

private func message(_ id: String) -> ChatMessage {
    ChatMessage(id: id, chatJid: "ws:test", sender: "assistant", senderName: "HappyClaw", content: id,
                timestamp: "2026-12-13T00:00:00Z", isFromMe: true)
}

@MainActor
@Suite("Split replies in the collection list")
struct ChatCollectionSplitRowsTests {
    private let layout: [(id: String, parts: Int)] = (0..<6).map { ("m\($0)", 1) } + [("tail", 3)]

    private func makeAdapter(_ surface: SplitRowsSurface) -> CollectionChatViewportAdapter {
        let adapter = CollectionChatViewportAdapter()
        adapter.surface = surface
        return adapter
    }

    /// Review blocker: only the head row of a split reply reported its message id, so a reader
    /// looking at its second part saw "no last message on screen", the bottom settle never
    /// finished, the tail nudge aimed at the head (several screens up) and the reading anchor
    /// saved the wrong message.
    @Test("A message whose later part alone is on screen is on screen, and is the reading anchor")
    func laterPartCountsAsTheMessage() {
        let surface = SplitRowsSurface()
        surface.lay(layout)
        surface.show(only: .messagePart("tail", 1))
        let adapter = makeAdapter(surface)
        #expect(surface.visibleMessageFrames.map(\.id) == ["tail"])
        #expect(adapter.isOnScreen("tail"))
        #expect(adapter.hasVisibleRows)
        #expect(adapter.topVisibleId(in: layout.map { message($0.id) }) == "tail")
    }

    @Test("Landing on the bottom of a split last message aims at its last part, and the controller does not nudge to its head")
    func bottomLandingUsesTheLastPart() {
        let surface = SplitRowsSurface()
        surface.lay(layout)
        let adapter = makeAdapter(surface)
        let last = surface.rowFrame(.messagePart("tail", 2))!
        adapter.scrollTo("tail", anchor: .bottom, animated: false)
        #expect(surface.geometry.contentOffsetY == surface.geometry.clamped(last.maxY - 800))
        #expect(surface.frame(ofMessage: "tail")?.minY == surface.rowFrame(.message("tail"))?.minY)

        // Reading the middle part at the bottom settle: no jump towards the head.
        surface.show(only: .messagePart("tail", 1))
        surface.offsets.removeAll()
        let controller = ChatScrollController(clock: ManualTestClock())
        controller.attach(adapter)
        controller.environment.messages = { [layout] in layout.map { message($0.id) } }
        controller.scrollToBottomNudgingTail()
        let head = surface.rowFrame(.message("tail"))!
        #expect(!surface.offsets.isEmpty)
        #expect(surface.offsets.allSatisfy { $0 > head.maxY })
        #expect(surface.geometry.isAt(surface.geometry.maxOffsetY))
    }

    /// Jumping to a search hit inside a split reply centred its head, not the text found.
    @Test("A centred jump with a focused part lands on that part; other jumps and anchors ignore it")
    func searchJumpLandsOnThePart() {
        let surface = SplitRowsSurface()
        surface.lay(layout)
        let adapter = makeAdapter(surface)
        adapter.focusPart(2, ofMessage: "tail")
        adapter.scrollTo("tail", anchor: .center, animated: false)
        let part = surface.rowFrame(.messagePart("tail", 2))!
        #expect(surface.geometry.contentOffsetY == surface.geometry.offset(toShow: part, at: .center))

        // A reading-anchor restore still means the message's start.
        adapter.scrollTo("tail", anchor: .top, animated: false)
        #expect(surface.geometry.contentOffsetY == surface.geometry.offset(toShow: surface.rowFrame(.message("tail"))!, at: .top))

        // Another jump clears the focus.
        adapter.scrollTo("m2", anchor: .center, animated: false)
        #expect(adapter.focusedPart == nil)
        adapter.scrollTo("tail", anchor: .center, animated: false)
        #expect(surface.geometry.contentOffsetY == surface.geometry.offset(toShow: surface.rowFrame(.message("tail"))!, at: .center))

        adapter.focusPart(0, ofMessage: "tail")
        #expect(adapter.focusedPart == nil)
        adapter.focusPart(1, ofMessage: "tail")
        adapter.scrollToBottom(animated: false)
        #expect(adapter.focusedPart == nil)
    }

    /// Re-review: centred jumps resolved through the union of all parts, so a hit in the head
    /// (part 0) and a centred restore landed in the middle of a reply several screens long.
    @Test("A part-0 search hit and a plain centred jump centre the head row, not the whole reply")
    func centredJumpUsesTheHead() {
        let surface = SplitRowsSurface()
        surface.lay(layout)
        let adapter = makeAdapter(surface)
        let head = surface.rowFrame(.message("tail"))!
        adapter.focusPart(0, ofMessage: "tail")
        adapter.scrollTo("tail", anchor: .center, animated: false)
        #expect(surface.geometry.contentOffsetY == surface.geometry.offset(toShow: head, at: .center))
        #expect(surface.geometry.contentOffsetY != surface.geometry.offset(toShow: surface.frame(ofMessage: "tail")!, at: .center))
        adapter.scrollTo("tail", anchor: .center, animated: true)
        #expect(surface.geometry.isAt(surface.geometry.offset(toShow: head, at: .center)))
        // Whole messages are unaffected.
        adapter.scrollTo("m3", anchor: .center, animated: false)
        #expect(surface.geometry.contentOffsetY == surface.geometry.offset(toShow: surface.rowFrame(.message("m3"))!, at: .center))
    }

    @Test("Row ids fold into their message; frames union in order of appearance")
    func framesUnionPerMessage() {
        #expect(ChatCollectionItemID.messagePart("a", 2).owningMessageId == "a")
        #expect(ChatCollectionItemID.message("a").owningMessageId == "a")
        #expect(ChatCollectionItemID.loadOlder.owningMessageId == nil)
        #expect(ChatCollectionItemID.messagePart("a", 2).messageId == nil)
        let rows: [(id: ChatCollectionItemID, frame: CGRect)] = [
            (.loadOlder, CGRect(x: 0, y: 0, width: 10, height: 10)),
            (.message("b"), CGRect(x: 0, y: 20, width: 10, height: 10)),
            (.messagePart("c", 1), CGRect(x: 0, y: 40, width: 10, height: 30)),
            (.messagePart("c", 2), CGRect(x: 0, y: 80, width: 10, height: 30)),
        ]
        let folded = ChatCollectionMessageFrames.union(rows)
        #expect(folded.map(\.id) == ["b", "c"])
        #expect(folded.last?.frame == CGRect(x: 0, y: 40, width: 10, height: 70))
        let ids: [ChatCollectionItemID] = [.message("b"), .message("c"), .messagePart("c", 1), .messagePart("c", 2), .liveTurn]
        #expect(ChatCollectionMessageFrames.rowParts(ids) == ["c": [1, 2]])
        // Folded code chunks leave gaps in the part indices; the frame still spans the rows shown.
        let sparse: [ChatCollectionItemID] = [.message("c"), .messagePart("c", 1), .messagePart("c", 5)]
        #expect(ChatCollectionMessageFrames.rowParts(sparse) == ["c": [1, 5]])
        let frames: [ChatCollectionItemID: CGRect] = [
            .message("c"): CGRect(x: 0, y: 0, width: 10, height: 10),
            .messagePart("c", 1): CGRect(x: 0, y: 10, width: 10, height: 10),
            .messagePart("c", 5): CGRect(x: 0, y: 20, width: 10, height: 30),
        ]
        #expect(ChatCollectionMessageFrames.frame(ofMessage: "c", parts: [1, 5]) { frames[$0] } == CGRect(x: 0, y: 0, width: 10, height: 50))
    }
}

@Suite("Collection list landings")
struct ChatCollectionLandingTests {
    /// Review: the list opened without a size, REST data arrived as a second (non-fresh) apply,
    /// and that apply cleared the pending fresh landing: the first sized layout started at the top.
    @Test("A fresh apply's bottom landing survives a later apply until the reader stops following")
    func freshLandingSurvivesNextApply() {
        let first = ChatCollectionSnapshotLanding.pendingFreshBottomRows(current: nil, isFollowing: true, isFresh: true, rowCount: 12)
        #expect(first == 12)
        let second = ChatCollectionSnapshotLanding.pendingFreshBottomRows(current: first, isFollowing: true, isFresh: false, rowCount: 41)
        #expect(second == 41)
        // A plain append to a list that already landed owes nothing.
        #expect(ChatCollectionSnapshotLanding.pendingFreshBottomRows(current: nil, isFollowing: true, isFresh: false, rowCount: 41) == nil)
        // The reader scrolled away: the landing is dropped.
        #expect(ChatCollectionSnapshotLanding.pendingFreshBottomRows(current: second, isFollowing: false, isFresh: false, rowCount: 41) == nil)
        #expect(ChatCollectionSnapshotLanding.pendingFreshBottomRows(current: nil, isFollowing: false, isFresh: true, rowCount: 41) == nil)
    }

    /// Scrolling up through short history: each row entering from the top is measured far under
    /// the 320 pt estimate and everything below it moves up. Whatever the layout did not offset
    /// itself (nothing, part, all of it), the reader's row stays put to within a point.
    @Test("The reader's row keeps its screen position while short rows above it are measured", arguments: [0.0, 0.4, 1.0])
    func readerRowDoesNotDrift(layoutCompensation: Double) {
        let estimate = ChatCollectionMetrics.estimatedRowHeight
        let spacing = ChatCollectionMetrics.rowSpacing
        let actual: [CGFloat] = [48, 72, 64, 120, 56, 88, 40, 300, 52, 60]
        // Rows 0..<n above the anchor still have the estimate; the anchor is row n.
        var heights = Array(repeating: estimate, count: actual.count)
        func minY(_ index: Int) -> CGFloat {
            ChatCollectionMetrics.topPadding + heights[..<index].reduce(0) { $0 + $1 + spacing }
        }
        let anchorIndex = actual.count
        var geometry = ChatCollectionGeometry(
            contentOffsetY: minY(anchorIndex) - 100 - 20, contentHeight: 40_000, boundsHeight: 800, insetTop: 100, insetBottom: 0
        )
        let screenY = minY(anchorIndex) - geometry.contentOffsetY
        for index in stride(from: actual.count - 1, through: 0, by: -1) {
            let anchor = ChatCollectionAnchor(id: .message("anchor"), minY: minY(anchorIndex))
            let offsetBefore = geometry.contentOffsetY
            let delta = actual[index] - heights[index]
            heights[index] = actual[index]
            geometry.contentHeight += delta
            geometry.contentOffsetY += delta * layoutCompensation
            if let target = ChatCollectionReaderHold.correctedOffset(
                anchor: anchor, offsetBefore: offsetBefore, anchorMinYAfter: minY(anchorIndex), geometry: geometry
            ) {
                geometry.contentOffsetY = target
            }
            #expect(abs((minY(anchorIndex) - geometry.contentOffsetY) - screenY) <= 1)
        }
    }

    @Test("A pass that moved nothing, or a correction past the content edge, leaves the offset")
    func readerHoldLeavesStillRows() {
        let geometry = ChatCollectionGeometry(contentOffsetY: 400, contentHeight: 4_000, boundsHeight: 800, insetTop: 100, insetBottom: 0)
        let anchor = ChatCollectionAnchor(id: .message("a"), minY: 520)
        #expect(ChatCollectionReaderHold.correctedOffset(anchor: anchor, offsetBefore: 400, anchorMinYAfter: 520, geometry: geometry) == nil)
        #expect(ChatCollectionReaderHold.correctedOffset(anchor: anchor, offsetBefore: 400, anchorMinYAfter: nil, geometry: geometry) == nil)
        #expect(ChatCollectionReaderHold.correctedOffset(anchor: anchor, offsetBefore: 400, anchorMinYAfter: 260, geometry: geometry) == 140)
        var top = geometry
        top.contentOffsetY = -100
        // Already at the top edge: a shift upward cannot be corrected past it.
        #expect(ChatCollectionReaderHold.correctedOffset(anchor: anchor, offsetBefore: -100, anchorMinYAfter: 300, geometry: top) == nil)
    }
}
