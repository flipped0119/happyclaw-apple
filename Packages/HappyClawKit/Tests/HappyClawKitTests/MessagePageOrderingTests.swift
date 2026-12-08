import Foundation
import Testing
@testable import HappyClawKit

struct MessagePageOrderingTests {
    private func row(_ id: String, _ timestamp: String, seq: Int?) -> ChatMessage {
        ChatMessage(id: id, chatJid: "web:w#agent:s", sender: "u", senderName: "U", content: id,
                    timestamp: timestamp, isFromMe: false, ingestSequence: seq)
    }

    @Test("chronological: sequence order wins over timestamps, including equal timestamps")
    func sortsBySequence() {
        let page = [row("c", "2026-12-01T10:00:01Z", seq: 22), row("b", "2026-12-01T10:00:05Z", seq: 21),
                    row("a", "2026-12-01T10:00:05Z", seq: 20)]
        #expect(MessagePageOrdering.chronological(page).map(\.id) == ["a", "b", "c"])
    }

    @Test("chronological: without a sequence on every row, falls back to the timestamp heuristic")
    func fallsBackToTimestamps() {
        let newestFirst = [row("b", "2026-12-01T10:00:02Z", seq: nil), row("a", "2026-12-01T10:00:01Z", seq: 5)]
        #expect(MessagePageOrdering.chronological(newestFirst).map(\.id) == ["a", "b"])
        let oldestFirst = [row("a", "2026-12-01T10:00:01Z", seq: nil), row("b", "2026-12-01T10:00:02Z", seq: nil)]
        #expect(MessagePageOrdering.chronological(oldestFirst).map(\.id) == ["a", "b"])
        // Same-timestamp server page without ingest_sequence (newest-first) reverses to oldest-first (R0-4.2).
        let sameSecondNewestFirst = [row("second", "2026-12-01T10:00:05Z", seq: nil), row("first", "2026-12-01T10:00:05Z", seq: nil)]
        #expect(MessagePageOrdering.chronological(sameSecondNewestFirst).map(\.id) == ["first", "second"])
        #expect(MessagePageOrdering.chronological([]).isEmpty)
    }

    @Test("olderPageCursor: lowest sequence among the leading sequenced rows")
    func cursorFromLeadingRows() {
        let loaded = [row("b", "t", seq: 7), row("a", "t", seq: 5), row("local", "t", seq: nil), row("x", "t", seq: 1)]
        #expect(MessagePageOrdering.olderPageCursor(loaded) == 5)
    }

    @Test("olderPageCursor: nil when the oldest row has no sequence, so the caller uses its timestamp")
    func cursorNilForUnsequencedOldest() {
        #expect(MessagePageOrdering.olderPageCursor([row("cached", "t", seq: nil), row("a", "t", seq: 3)]) == nil)
        #expect(MessagePageOrdering.olderPageCursor([]) == nil)
    }

    @Test("with: changes only the edited fields and keeps every other field, ingestSequence included")
    func withPreservesFields() {
        let original = ChatMessage(id: "m", chatJid: "j", sender: "s", senderName: "S", content: "c",
                                   timestamp: "t", isFromMe: true, turnId: "turn", deliveryRunId: "run",
                                   sourceKind: "final", ingestSequence: 42)
        let copy = original.with { $0.hasTrace = true }
        #expect(copy.hasTrace == true)
        var expected = original
        expected.hasTrace = true
        #expect(copy == expected)
        #expect(copy.ingestSequence == 42)
    }
}
