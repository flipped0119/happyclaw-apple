import Testing
@testable import HappyClawFeatures

private struct Row: Identifiable, Equatable { let id: String }
private func ids(_ range: Range<Int>) -> [String] { range.map { "m\($0)" } }

@Suite("ChatTimelineShape")
struct ChatTimelineShapeTests {
    @Test func plainAppendIsNotReshaped() {
        let old = ChatTimelineShape(tailIds: ids(0..<10), showsLiveTurn: false)
        #expect(!ChatTimelineShape.isReshaped(from: old, to: ChatTimelineShape(tailIds: ids(0..<12), showsLiveTurn: true)))
        #expect(!ChatTimelineShape.isReshaped(from: old, to: old))
    }

    @Test func appendPastTrackedWindowIsNotReshaped() {
        let n = ChatTimelineShape.trackedTailCount
        let old = ChatTimelineShape(tailIds: ids(0..<n), showsLiveTurn: false)
        let new = ChatTimelineShape(tailIds: ids(0..<(n + 3)), showsLiveTurn: false)
        #expect(new.tailIds.count == n)
        #expect(!ChatTimelineShape.isReshaped(from: old, to: new))
    }

    /// Steer: the queued follow-up was hidden; once promoted it shows at its original timestamp,
    /// above the newest row, and the streaming row is taken down for the interrupt partial.
    @Test func steeredFollowUpInsertedAboveTailIsReshaped() {
        let old = ChatTimelineShape(tailIds: ids(0..<10), showsLiveTurn: true)
        var newIds = ids(0..<10)
        newIds.insert("steer", at: 9)
        #expect(ChatTimelineShape.isReshaped(from: old, to: ChatTimelineShape(tailIds: newIds, showsLiveTurn: true)))
        #expect(ChatTimelineShape.isReshaped(from: old, to: ChatTimelineShape(tailIds: ids(0..<10), showsLiveTurn: false)))
        // A reply that finishes normally hands over to its final row: not a reshape.
        #expect(!ChatTimelineShape.isReshaped(from: old, to: ChatTimelineShape(tailIds: ids(0..<11), showsLiveTurn: false)))
        #expect(ChatTimelineShape.isReshaped(from: old, to: ChatTimelineShape(tailIds: ids(0..<9), showsLiveTurn: true)))
    }

    @Test func reorderAndRowsAboveOldTopAreReshaped() {
        let old = ChatTimelineShape(tailIds: ["a", "b", "c"], showsLiveTurn: false)
        #expect(ChatTimelineShape.isReshaped(from: old, to: ChatTimelineShape(tailIds: ["a", "c", "b"], showsLiveTurn: false)))
        // Older rows revealed above a short window are not a reshape.
        #expect(!ChatTimelineShape.isReshaped(from: old, to: ChatTimelineShape(tailIds: ["x", "a", "b", "c"], showsLiveTurn: false)))
        #expect(ChatTimelineShape.isReshaped(from: old, to: ChatTimelineShape(tailIds: ["a", "x", "b", "c"], showsLiveTurn: false)))
        #expect(ChatTimelineShape.isReshaped(from: old, to: ChatTimelineShape(tailIds: ["x", "y"], showsLiveTurn: false)))
        #expect(!ChatTimelineShape.isReshaped(from: ChatTimelineShape(tailIds: [], showsLiveTurn: false),
                                              to: ChatTimelineShape(tailIds: ["x"], showsLiveTurn: false)))
    }

    @Test func localEchoReplacedByServerIdIsNotReshaped() {
        let old = ChatTimelineShape(tailIds: ["a", "b", "local"], showsLiveTurn: false)
        #expect(!ChatTimelineShape.isReshaped(from: old, to: ChatTimelineShape(tailIds: ["a", "b", "server"], showsLiveTurn: false)))
    }

    @Test func sessionSwitchIsNotReshaped() {
        let old = ChatTimelineShape(sessionKey: "a", tailIds: ["a1", "a2"], showsLiveTurn: true)
        let new = ChatTimelineShape(sessionKey: "b", tailIds: ["b1"], showsLiveTurn: false)
        #expect(!ChatTimelineShape.isReshaped(from: old, to: new))
    }

    /// A pinned window whose first row is replaced (local echo -> server id) after more rows were
    /// appended must keep its start row; counting back from the tail used to drop rows from the top.
    @Test func renderWindowKeepsStartWhenStartRowIsReplacedAfterAppends() {
        var all = (0..<100).map { Row(id: "m\($0)") }
        var w = ChatRenderWindow()
        w.anchor(all, sessionKey: "s")
        let first = w.visible(all, sessionKey: "s").first?.id
        #expect(first == "m60")
        all.append(contentsOf: (100..<106).map { Row(id: "m\($0)") })
        all[60] = Row(id: "server-60")
        let visible = w.visible(all, sessionKey: "s")
        #expect(visible.first?.id == "server-60")
        #expect(visible.count == 46)
    }
}
