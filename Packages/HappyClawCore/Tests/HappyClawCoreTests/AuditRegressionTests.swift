import Foundation
import Testing
@testable import HappyClawCore

@Suite("Audit cloud and refresh regressions")
struct AuditRegressionTests {
    @Test("Deletion tombstones survive round trips and offline stale devices, while newer edits win")
    func deletionMerge() throws {
        let bookmark = SavedServerBookmark(serverURL: "https://claw.example.com", username: "alice", lastUsedAt: 10)
        let stale = CloudSyncSnapshot(bookmarks: [bookmark], drafts: ["identity::session": SyncedDraft(text: "old", updatedAt: 10)])
        let deleted = CloudSyncSnapshot(draftDeletions: ["identity::session": 20], bookmarkDeletions: [bookmark.id: 20])
        let merged = CloudSyncEngine.merge(local: stale, remote: deleted, now: 30)
        #expect(merged.drafts.isEmpty)
        #expect(merged.bookmarks.isEmpty)
        #expect(CloudSyncEngine.merge(local: deleted, remote: stale, now: 30) == merged)
        let roundTrip = try JSONDecoder().decode(CloudSyncSnapshot.self, from: JSONEncoder().encode(merged))
        #expect(CloudSyncEngine.merge(local: roundTrip, remote: stale, now: 30).drafts.isEmpty)
        let edited = CloudSyncSnapshot(drafts: ["identity::session": SyncedDraft(text: "new", updatedAt: 21)])
        #expect(CloudSyncEngine.merge(local: roundTrip, remote: edited, now: 30).drafts["identity::session"]?.text == "new")
        let tied = CloudSyncSnapshot(drafts: ["identity::session": SyncedDraft(text: "tie", updatedAt: 20)])
        #expect(CloudSyncEngine.merge(local: roundTrip, remote: tied, now: 30).drafts.isEmpty)
    }

    @Test("Old snapshots decode without tombstones")
    func legacySnapshot() throws {
        let data = Data(#"{"appearanceUpdatedAt":0,"bookmarks":[],"drafts":{},"selectionUpdatedAt":0}"#.utf8)
        let snapshot = try JSONDecoder().decode(CloudSyncSnapshot.self, from: data)
        #expect(snapshot.draftDeletions == nil)
        #expect(snapshot.bookmarkDeletions == nil)
    }

    @Test("A cancelled refresh cannot mark a reset coalescer fresh")
    @MainActor
    func retiredRefresh() async {
        let coalescer = HCCoalescedRefresh()
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        let task = Task {
            await coalescer.run(key: "test") {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return true
            }
        }
        for await _ in started.stream { break }
        coalescer.resetAll()
        released.continuation.yield(())
        await task.value
        #expect(!coalescer.isFresh("test", ttl: 60))
    }
    @Test("Normalization prunes tombstones older than 30 days and retains the boundary")
    func tombstoneRetention() throws {
        let now: TimeInterval = 10_000_000
        let boundary = now - CloudSyncEngine.deletionRetention
        let deletions = ["expired": boundary - 1, "boundary": boundary, "recent": now]
        let snapshot = CloudSyncSnapshot(
            bookmarks: [SavedServerBookmark(serverURL: "expired", username: "alice", lastUsedAt: boundary - 2)],
            drafts: ["expired": SyncedDraft(text: "stale", updatedAt: boundary - 2)],
            draftDeletions: deletions, bookmarkDeletions: deletions)
        let result = CloudSyncEngine.normalize(snapshot, now: now)
        #expect(result.draftDeletions == ["boundary": boundary, "recent": now])
        #expect(result.bookmarkDeletions == result.draftDeletions)
        #expect(result.drafts.isEmpty && result.bookmarks.isEmpty)
        #expect(CloudSyncEngine.normalize(result, now: now) == result)
        let decoded = try JSONDecoder().decode(CloudSyncSnapshot.self, from: JSONEncoder().encode(result))
        #expect(decoded == result)
    }

}
