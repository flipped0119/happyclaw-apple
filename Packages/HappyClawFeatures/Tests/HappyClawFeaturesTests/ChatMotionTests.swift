import Foundation
import Testing
import HappyClawKit
@testable import HappyClawFeatures

@Suite("Chat fresh-row entrance")
struct ChatMotionTests {
    private func message(_ id: String, at date: Date, fromAssistant: Bool = false) -> ChatMessage {
        ChatMessage(id: id, chatJid: "web:a#agent:s", sender: "u", senderName: "u", content: id,
                    timestamp: ISO8601DateFormatter().string(from: date), isFromMe: fromAssistant)
    }

    @Test("Only new, recent tail rows of an already-shown session animate")
    func freshTailOnly() {
        let now = Date()
        let old = (1...3).map { message("m\($0)", at: now.addingTimeInterval(-600)) }
        var rows = ChatFreshRows()
        // First render of a session: nothing animates.
        #expect(rows.freshIds(in: old, sessionKey: "s", isPending: { _ in false }, now: now).isEmpty)
        rows.observe(old.map(\.id), sessionKey: "s")

        let fresh = message("m4", at: now.addingTimeInterval(-1))
        let stale = message("m5", at: now.addingTimeInterval(-10))
        #expect(rows.freshIds(in: old + [fresh], sessionKey: "s", isPending: { _ in false }, now: now) == ["m4"])
        // Arrived late (history refresh): no motion unless it is our own pending send.
        #expect(rows.freshIds(in: old + [stale], sessionKey: "s", isPending: { _ in false }, now: now).isEmpty)
        #expect(rows.freshIds(in: old + [stale], sessionKey: "s", isPending: { $0 == "m5" }, now: now) == ["m5"])
        // Pagination prepends: not at the tail, no motion.
        let older = message("m0", at: now)
        #expect(rows.freshIds(in: [older] + old, sessionKey: "s", isPending: { _ in false }, now: now).isEmpty)
        // Session switch: the other session's rows appear without motion.
        #expect(rows.freshIds(in: old + [fresh], sessionKey: "other", isPending: { _ in false }, now: now).isEmpty)
    }
}
