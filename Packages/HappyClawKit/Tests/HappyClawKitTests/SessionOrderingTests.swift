import Testing
@testable import HappyClawKit

@Suite("SessionOrdering")
struct SessionOrderingTests {
    @Test("Pinned sessions come first, then newest activity")
    func sortsPinnedBeforeUnpinnedByActivity() {
        let sessions = [
            SessionInfo(id: "s1", name: "Old Unpinned", createdAt: "2026-12-01T08:00:00Z", lastActiveAt: "2026-12-02T10:00:00Z"),
            SessionInfo(id: "s2", name: "New Unpinned", createdAt: "2026-12-04T08:00:00Z", lastActiveAt: "2026-12-05T08:00:00Z"),
            SessionInfo(id: "s3", name: "Pinned Older", createdAt: "2026-12-01T08:00:00Z", lastActiveAt: "2026-12-01T09:00:00Z", pinnedAt: "2026-12-01T10:00:00Z"),
            SessionInfo(id: "s4", name: "Pinned Newer", createdAt: "2026-12-01T08:00:00Z", lastActiveAt: "2026-12-04T09:00:00Z", pinnedAt: "2026-12-02T10:00:00Z"),
        ]

        let sorted = SessionOrdering.sort(sessions)
        #expect(sorted.map(\.id) == ["s4", "s3", "s2", "s1"])
    }

    @Test("Spawn sessions follow every conversation, as the server lists them")
    func spawnSessionsFollowConversations() {
        let sessions = [
            SessionInfo(id: "spawn", name: "sw", kind: "spawn", createdAt: "2026-12-06T08:00:00Z"),
            SessionInfo(id: "old", name: "o", createdAt: "2026-12-01T08:00:00Z"),
            SessionInfo(id: "pinned", name: "p", createdAt: "2026-11-01T08:00:00Z", pinnedAt: "2026-11-02T08:00:00Z"),
            SessionInfo(id: "legacy", name: "l", kind: nil, createdAt: "2026-12-02T08:00:00Z"),
            // Spawns sort by creation only (server `created_at DESC`): activity and pins do not move them.
            SessionInfo(id: "spawn-older", name: "sw", kind: "spawn", createdAt: "2026-12-05T08:00:00Z",
                        lastActiveAt: "2026-12-07T08:00:00Z", pinnedAt: "2026-12-07T09:00:00Z"),
        ]
        let ids = SessionOrdering.sort(sessions).map(\.id)
        #expect(ids == ["pinned", "legacy", "old", "spawn", "spawn-older"])
    }

    @Test("Fractional and plain timestamps compare by instant, unparsable ones sort last")
    func mixesTimestampFormats() {
        let sessions = [
            SessionInfo(id: "plain", name: "p", createdAt: "2026-12-01T08:00:00Z", lastActiveAt: "2026-12-03T10:00:00Z"),
            SessionInfo(id: "bad", name: "b", createdAt: "not-a-date"),
            SessionInfo(id: "frac", name: "f", createdAt: "2026-12-01T08:00:00Z", lastActiveAt: "2026-12-03T10:00:00.500Z"),
            SessionInfo(id: "created", name: "c", createdAt: "2026-12-02T08:00:00Z"),
        ]
        #expect(SessionOrdering.sort(sessions).map(\.id) == ["frac", "plain", "created", "bad"])
        #expect(SessionOrdering.sort([]).isEmpty)
    }

    @Test("Runtime JID splits and joins cleanly")
    func sessionAddressRoundTrip() {
        let jid = SessionAddress.runtimeJid(workspaceJid: "web:abc", sessionId: "sess-1")
        #expect(jid == "web:abc#agent:sess-1")
        let parts = SessionAddress.split(jid)
        #expect(parts.workspaceJid == "web:abc")
        #expect(parts.sessionId == "sess-1")
    }
}
