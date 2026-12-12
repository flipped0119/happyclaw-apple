import Foundation
import HappyClawKit
import Testing
@testable import HappyClawFeatures

@MainActor
struct MessageDeltaResyncTests {
    private func message(_ id: String, _ seq: Int?) -> ChatMessage {
        var m = ChatMessage(id: id, chatJid: "web:w#agent:s", sender: "u", senderName: "U", content: id,
                            timestamp: "2026-12-01T00:00:0\(seq ?? 9)Z", isFromMe: false)
        m.ingestSequence = seq
        return m
    }

    @Test func deltaOnlyWithinFullPageWindow() {
        let now = Date()
        #expect(!AppStoreSyncExecutor.allowsDelta(lastFullPageAt: nil, now: now))
        #expect(AppStoreSyncExecutor.allowsDelta(lastFullPageAt: now.addingTimeInterval(-60), now: now))
        #expect(!AppStoreSyncExecutor.allowsDelta(
            lastFullPageAt: now.addingTimeInterval(-AppStoreSyncExecutor.fullPageRefreshInterval), now: now))
    }

    @Test func cursorIsNewestConfirmedSequence() {
        let rows = [message("a", 3), message("b", 7), message("local-x", 99), message("ws", nil)]
        #expect(AppStoreSyncExecutor.deltaCursor(existing: rows, hasPlaceholders: false) == 7)
        #expect(AppStoreSyncExecutor.deltaCursor(existing: rows, hasPlaceholders: true) == nil)
        #expect(AppStoreSyncExecutor.deltaCursor(existing: [message("ws", nil)], hasPlaceholders: false) == nil)
    }

    @Test func deltaMergesAfterConfirmedRows() {
        let existing = [message("a", 3), message("b", 7), message("pending-1", nil), message("ws", nil)]
        let merged = AppStoreSyncExecutor.mergeDelta(existing: existing, delta: [message("ws", 8), message("c", 9)])
        #expect(merged.map(\.id) == ["a", "b", "ws", "c"])
    }
}
