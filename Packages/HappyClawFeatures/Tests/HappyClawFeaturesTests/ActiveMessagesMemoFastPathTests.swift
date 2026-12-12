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
}
