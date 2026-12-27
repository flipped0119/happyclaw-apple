import Foundation
import HappyClawCore
import HappyClawKit
import Testing

@Suite("Core policy helpers")
struct CorePolicyMigrationTests {
    @Test("HCDraftPersistencePolicy computes strictly monotonic timestamps and detects remote changes")
    func draftPersistencePolicyMonotonicAndRemoteChanges() {
        #expect(HCDraftPersistencePolicy.nextMonotonicTimestamp(now: 100, existingUpdatedAt: nil, deletionTimestamp: nil) == 100)
        #expect(HCDraftPersistencePolicy.nextMonotonicTimestamp(now: 100, existingUpdatedAt: 100, deletionTimestamp: nil) > 100)
        #expect(HCDraftPersistencePolicy.nextMonotonicTimestamp(now: 100, existingUpdatedAt: 90, deletionTimestamp: 105) > 105)

        let local = ["s1": SyncedDraft(text: "a", updatedAt: 10), "s2": SyncedDraft(text: "b", updatedAt: 20)]
        let remote = ["s1": SyncedDraft(text: "a2", updatedAt: 15), "s3": SyncedDraft(text: "c", updatedAt: 5)]
        let changed = HCDraftPersistencePolicy.remoteChangedDraftKeys(
            localDrafts: local,
            localDeletions: ["s3": 10],
            remoteDrafts: remote,
            remoteDeletions: ["s2": 20]
        )
        #expect(changed == Set(["s1", "s2"]))
    }

    @Test("HCCoalescedWrite flushes latest pending write and cancel discards it")
    @MainActor
    func coalescedWriteFlushAndCancel() {
        let writer = HCCoalescedWrite(delay: .seconds(60))
        var values: [Int] = []
        writer.schedule { values.append(1) }
        writer.schedule { values.append(2) }
        #expect(writer.hasPending)
        HCCoalescedWrite.flush(writer)
        #expect(!writer.hasPending)
        #expect(values == [2])

        writer.schedule { values.append(3) }
        writer.cancel()
        #expect(!writer.hasPending)
        writer.flush()
        #expect(values == [2])
    }

    @Test("SessionMessageDiskCachePolicy filters ephemeral messages and builds stable scoped keys")
    func diskCachePolicyFiltersAndKeys() {
        let normal = ChatMessage(id: "m1", chatJid: "ws", sender: "u", senderName: "U", content: "hi", timestamp: "2026-12-01T00:00:00Z", isFromMe: false)
        let reply = ChatMessage(id: "reply-1", chatJid: "ws", sender: "b", senderName: "B", content: "x", timestamp: "2026-12-01T00:00:01Z", isFromMe: true)
        let local = ChatMessage(id: "local-1", chatJid: "ws", sender: "u", senderName: "U", content: "y", timestamp: "2026-12-01T00:00:02Z", isFromMe: false)
        let pending = ChatMessage(id: "pending-1", chatJid: "ws", sender: "u", senderName: "U", content: "z", timestamp: "2026-12-01T00:00:03Z", isFromMe: false)

        #expect(!SessionMessageDiskCachePolicy.isEphemeralMessage(normal))
        #expect(SessionMessageDiskCachePolicy.isEphemeralMessage(reply))
        #expect(SessionMessageDiskCachePolicy.isEphemeralMessage(local))
        #expect(SessionMessageDiskCachePolicy.isEphemeralMessage(pending))

        let persisted = SessionMessageDiskCachePolicy.persistableMessages(from: [normal, reply, local, pending])
        #expect(persisted.map(\.id) == ["m1"])

        let k1 = SessionMessageDiskCachePolicy.cacheKey(identityNamespace: "ns", serverURL: " https://Example.COM ", userId: "u1", sessionKey: "s1")
        let k2 = SessionMessageDiskCachePolicy.cacheKey(identityNamespace: "ns", serverURL: "https://example.com", userId: "u1", sessionKey: "s1")
        let k3 = SessionMessageDiskCachePolicy.cacheKey(identityNamespace: "ns", serverURL: "https://example.com", userId: "u2", sessionKey: "s1")
        #expect(k1 == k2)
        #expect(k1 != k3)
        #expect(k1.hasPrefix("session_messages_"))
    }

    @Test("PlatformDomainKey, PersistenceDefaultsKeys, ShareFiles, and UserNotificationCenterAvailability invariants")
    func coreConstantsAndShareFiles() throws {
        #expect(PlatformDomainKey.overview == [PlatformDomainKey.workItems, PlatformDomainKey.inboxQuestions])
        #expect(PersistenceDefaultsKeys.bookmarkDeletions == "happyclaw.bookmark_deletions.v1")
        #expect(PersistenceDefaultsKeys.draftDeletions == "happyclaw.draft_deletions.v1")

        let url = try ShareFiles.write(Data("hello".utf8), name: "../nested/test.txt")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(url.lastPathComponent == "test.txt")
        #expect(try Data(contentsOf: url) == Data("hello".utf8))

        #expect(UserNotificationCenterAvailability.isAvailable(bundleURL: URL(fileURLWithPath: "/Apps/HappyClaw.app")))
        #expect(!UserNotificationCenterAvailability.isAvailable(bundleURL: URL(fileURLWithPath: "/tmp/Runner.xctest")))
    }
}
