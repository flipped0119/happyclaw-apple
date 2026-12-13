import Foundation
import Testing
import HappyClawKit
@testable import HappyClawFeatures

@Suite("ActiveMessagesMemo fast path")
struct ActiveMessagesMemoFastPathTests {
    private func msg(_ id: String, ts: String, fromMe: Bool = false) -> ChatMessage {
        ChatMessage(id: id, chatJid: "k", sender: "u", senderName: "我", content: id, timestamp: ts, isFromMe: fromMe)
    }

    @Test("No outbox work for the session: sender is never read and the memo stays warm")
    func emptyOutboxSkipsSenderAndRebuild() {
        let memo = ActiveMessagesMemo()
        let messages = [msg("m1", ts: "2026-12-06T00:00:00Z")]
        var senderReads = 0
        func sender() -> String { senderReads += 1; return "me" }
        for _ in 0..<3 {
            _ = memo.timeline(sessionKey: "k", messages: messages, pendingOutgoing: [:], followUps: [],
                              sender: sender(), senderName: "我")
        }
        #expect(senderReads == 0)
        #expect(memo.rebuildCount == 1)
    }

    @Test("An equal list in new storage is compared once, then recognized by storage")
    func equalContentNewStorageIsAdopted() {
        let memo = ActiveMessagesMemo()
        let original = (0..<50).map { msg("m\($0)", ts: String(format: "2026-12-06T00:%02d:00Z", $0)) }
        _ = memo.timeline(sessionKey: "k", messages: original, pendingOutgoing: [:], followUps: [], sender: "me", senderName: "我")
        // Same content, different buffer (what a reconcile writes back into the store).
        var copy = original
        copy.append(msg("tmp", ts: "2026-12-06T01:00:00Z"))
        copy.removeLast()
        let copyBase = copy.withUnsafeBufferPointer { $0.baseAddress }
        #expect(copyBase != original.withUnsafeBufferPointer { $0.baseAddress })

        for _ in 0..<5 {
            _ = memo.timeline(sessionKey: "k", messages: copy, pendingOutgoing: [:], followUps: [], sender: "me", senderName: "我")
        }
        #expect(memo.rebuildCount == 1)
        #expect(memo.contentComparisonCount == 1)
    }

    @Test("A changed message in new storage still rebuilds the timeline")
    func changedContentRebuilds() {
        let memo = ActiveMessagesMemo()
        let original = [msg("a", ts: "2026-12-06T00:00:00Z"), msg("b", ts: "2026-12-06T00:01:00Z")]
        _ = memo.timeline(sessionKey: "k", messages: original, pendingOutgoing: [:], followUps: [], sender: "me", senderName: "我")
        var edited = original
        edited[1] = ChatMessage(id: "b", chatJid: "k", sender: "u", senderName: "我", content: "edited",
                                timestamp: "2026-12-06T00:01:00Z", isFromMe: false)
        let result = memo.timeline(sessionKey: "k", messages: edited, pendingOutgoing: [:], followUps: [], sender: "me", senderName: "我")
        #expect(memo.rebuildCount == 2)
        #expect(result.last?.content == "edited")
        // A different session never reuses the cache, even for the same array.
        _ = memo.timeline(sessionKey: "other", messages: edited, pendingOutgoing: [:], followUps: [], sender: "me", senderName: "我")
        #expect(memo.rebuildCount == 3)
    }
}
