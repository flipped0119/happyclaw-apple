import Foundation
import Testing
@testable import HappyClawCore

@Suite("CloudSyncEngine")
struct CloudSyncTests {
    @Test("Merges appearance, bookmarks, drafts, and selection using last-write-wins timestamps")
    func mergesSnapshotsByTimestamp() {
        let local = CloudSyncSnapshot(
            appearance: AppearancePreferences(colorScheme: .teal, appearanceMode: .light),
            appearanceUpdatedAt: 100,
            bookmarks: [
                SavedServerBookmark(serverURL: "https://a.example.com", username: "alice", lastUsedAt: 200),
                SavedServerBookmark(serverURL: "https://b.example.com", username: "bob", lastUsedAt: 150),
            ],
            drafts: [
                "web:w1#agent:s1": SyncedDraft(text: "local older", updatedAt: 100),
                "web:w1#agent:s2": SyncedDraft(text: "local newer", updatedAt: 300),
            ],
            lastWorkspaceJid: "web:w1",
            lastSessionId: "s2",
            selectionUpdatedAt: 300
        )

        let remote = CloudSyncSnapshot(
            appearance: AppearancePreferences(colorScheme: .orange, appearanceMode: .dark),
            appearanceUpdatedAt: 250,
            bookmarks: [
                SavedServerBookmark(serverURL: "https://a.example.com", username: "alice-new", lastUsedAt: 400),
                SavedServerBookmark(serverURL: "https://c.example.com", username: "carol", lastUsedAt: 350),
            ],
            drafts: [
                "web:w1#agent:s1": SyncedDraft(text: "remote newer", updatedAt: 250),
                "web:w1#agent:s2": SyncedDraft(text: "remote older", updatedAt: 120),
            ],
            lastWorkspaceJid: "web:w2",
            lastSessionId: "s9",
            selectionUpdatedAt: 200
        )

        let merged = CloudSyncEngine.merge(local: local, remote: remote)
        #expect(merged.appearance == AppearancePreferences(colorScheme: .orange, appearanceMode: .dark))
        #expect(merged.appearanceUpdatedAt == 250)
        #expect(merged.bookmarks.map(\.serverURL) == ["https://a.example.com", "https://c.example.com", "https://b.example.com"])
        #expect(merged.bookmarks.first?.username == "alice-new")
        #expect(merged.drafts["web:w1#agent:s1"]?.text == "remote newer")
        #expect(merged.drafts["web:w1#agent:s2"]?.text == "local newer")
        #expect(merged.lastWorkspaceJid == "web:w1")
        #expect(merged.lastSessionId == "s2")
    }

    @Test("Round-trips snapshots through in-memory KVS store and enforces bounds")
    func roundTripAndBounds() {
        let backing = InMemoryKeyValueCloudStore()
        let engine = CloudSyncEngine(store: backing)

        var manyDrafts: [String: SyncedDraft] = [:]
        for idx in 0 ..< 25 {
            manyDrafts["s-\(idx)"] = SyncedDraft(text: "draft \(idx)", updatedAt: TimeInterval(idx))
        }
        manyDrafts["blank"] = SyncedDraft(text: "   \n  ", updatedAt: 999)
        manyDrafts["huge"] = SyncedDraft(text: String(repeating: "a", count: 5_000), updatedAt: 1_000)

        let saved = engine.saveSnapshot(CloudSyncSnapshot(drafts: manyDrafts))
        #expect(saved.drafts.count == CloudSyncEngine.maxDrafts)
        #expect(saved.drafts["blank"] == nil)
        #expect(saved.drafts["huge"]?.text.count == CloudSyncEngine.maxDraftCharacters)

        let loaded = engine.loadRemoteSnapshot()
        #expect(loaded == saved)
        #expect(backing.currentSyncCount >= 2)
    }

    @Test("旧云快照中的置顶字段被丢弃，其余设备数据仍可合并并写回")
    func legacySessionPinsAreDiscardedByCloudSync() throws {
        let backing = InMemoryKeyValueCloudStore()
        let engine = CloudSyncEngine(store: backing)
        let legacy = #"{"appearanceUpdatedAt":10,"drafts":{"chat":{"text":"旧版草稿","updatedAt":20}},"pinnedSessions":{"chat":{"pinned":true,"updatedAt":100}}}"#
        backing.set(Data(legacy.utf8), forKey: CloudSyncEngine.snapshotKey)
        let loaded = try #require(engine.loadRemoteSnapshot())
        #expect(loaded.drafts["chat"]?.text == "旧版草稿")
        let merged = CloudSyncEngine.merge(local: CloudSyncSnapshot(), remote: loaded)
        engine.saveSnapshot(merged)
        let bytes = try #require(backing.data(forKey: CloudSyncEngine.snapshotKey))
        let wire = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        #expect(wire["pinnedSessions"] == nil)
        #expect(engine.loadRemoteSnapshot()?.drafts["chat"]?.text == "旧版草稿")
    }

    @Test("本地置顶缓存上限优先保留有效置顶，而不是更新的取消置顶记录")
    func boundedLocalSessionPinsPreserveActivePins() {
        var local: [String: SyncedSessionPin] = [:]
        for index in 0..<110 {
            local["unpinned-\(index)"] = SyncedSessionPin(pinned: false, pinnedAt: nil, updatedAt: TimeInterval(index + 2))
        }
        local["pinned"] = SyncedSessionPin(pinned: true, pinnedAt: "2026-12-06T01:00:00Z", updatedAt: 1)
        let bounded = SyncedSessionPin.boundedLocalCache(local)
        #expect(bounded.count == 100)
        #expect(bounded["pinned"] == local["pinned"])
        #expect(bounded["unpinned-109"] == local["unpinned-109"])
        #expect(bounded["unpinned-0"] == nil)
    }
}

extension CloudSyncTests {
    @Test("草稿与服务器书签的删除记录在旧设备合并后仍有效")
    func draftAndBookmarkTombstonesSurvivePersistence() throws {
        let now = Date().timeIntervalSince1970
        let key = "alice::web:home#agent:s2"
        let backing = InMemoryKeyValueCloudStore()
        let engine = CloudSyncEngine(store: backing)
        let local = CloudSyncSnapshot(
            draftDeletions: [key: now],
            bookmarkDeletions: ["https://a.example.com": now]
        )
        engine.saveSnapshot(local)
        let reloaded = try #require(engine.loadRemoteSnapshot())
        #expect(reloaded == local)
        let stale = CloudSyncSnapshot(
            bookmarks: [SavedServerBookmark(serverURL: "https://a.example.com", username: "alice", lastUsedAt: now - 10)],
            drafts: [key: SyncedDraft(text: "deleted draft", updatedAt: now - 10)]
        )
        let merged = CloudSyncEngine.merge(local: reloaded, remote: stale, now: now)
        #expect(merged.drafts.isEmpty)
        #expect(merged.bookmarks.isEmpty)
        #expect(merged.draftDeletions?[key] == now)
        #expect(merged.bookmarkDeletions?["https://a.example.com"] == now)
    }

    @Test("UbiquitousKeyValueStoreAdapter validates both xcconfig string/Bool flags and signed TeamIdentifierPrefix")
    func kvsEntitlementGateHonorsSignedPrefixAndStringFlags() {
        let bundleID = "io.happyclaw.ios"

        // Default disabled / missing Info.plist flags stay off
        #expect(!UbiquitousKeyValueStoreAdapter.isEntitlementDeclared(in: nil, bundleIdentifier: bundleID))
        #expect(!UbiquitousKeyValueStoreAdapter.isEntitlementDeclared(in: [:], bundleIdentifier: bundleID))
        #expect(!UbiquitousKeyValueStoreAdapter.isEntitlementDeclared(
            in: ["HappyClawICloudKVSEnabled": "NO", "HappyClawICloudKVStoreIdentifier": "ABCDE12345.io.happyclaw.ios"],
            bundleIdentifier: bundleID
        ))

        // Missing or non-String `HappyClawICloudKVStoreIdentifier`, or nil/blank `bundleIdentifier`, must fail closed
        #expect(!UbiquitousKeyValueStoreAdapter.isEntitlementDeclared(
            in: ["HappyClawICloudKVSEnabled": "YES"],
            bundleIdentifier: bundleID
        ))
        #expect(!UbiquitousKeyValueStoreAdapter.isEntitlementDeclared(
            in: ["HappyClawICloudKVSEnabled": "YES", "HappyClawICloudKVStoreIdentifier": true],
            bundleIdentifier: bundleID
        ))
        #expect(!UbiquitousKeyValueStoreAdapter.isEntitlementDeclared(
            in: ["HappyClawICloudKVSEnabled": "YES", "HappyClawICloudKVStoreIdentifier": 123],
            bundleIdentifier: bundleID
        ))
        #expect(!UbiquitousKeyValueStoreAdapter.isEntitlementDeclared(
            in: ["HappyClawICloudKVSEnabled": "YES", "HappyClawICloudKVStoreIdentifier": "ABCDE12345.io.happyclaw.ios"],
            bundleIdentifier: nil
        ))
        #expect(!UbiquitousKeyValueStoreAdapter.isEntitlementDeclared(
            in: ["HappyClawICloudKVSEnabled": "YES", "HappyClawICloudKVStoreIdentifier": "ABCDE12345.io.happyclaw.ios"],
            bundleIdentifier: "   "
        ))

        // Unsigned Simulator smoke run (DEVELOPMENT_TEAM="" -> empty TeamIdentifierPrefix) and malformed prefixes must stay off
        #expect(!UbiquitousKeyValueStoreAdapter.isEntitlementDeclared(
            in: ["HappyClawICloudKVSEnabled": "YES", "HappyClawICloudKVStoreIdentifier": "io.happyclaw.ios"],
            bundleIdentifier: bundleID
        ))
        #expect(!UbiquitousKeyValueStoreAdapter.isEntitlementDeclared(
            in: ["HappyClawICloudKVSEnabled": "YES", "HappyClawICloudKVStoreIdentifier": ".io.happyclaw.ios"],
            bundleIdentifier: bundleID
        ))
        #expect(!UbiquitousKeyValueStoreAdapter.isEntitlementDeclared(
            in: ["HappyClawICloudKVSEnabled": "YES", "HappyClawICloudKVStoreIdentifier": "ABCDE12345.io.happyclaw.other"],
            bundleIdentifier: bundleID
        ))
        #expect(!UbiquitousKeyValueStoreAdapter.isEntitlementDeclared(
            in: ["HappyClawICloudKVSEnabled": "YES", "HappyClawICloudKVStoreIdentifier": "$(TeamIdentifierPrefix)io.happyclaw.ios"],
            bundleIdentifier: bundleID
        ))

        // Signed device / TestFlight build with TeamIdentifierPrefix enables iCloud KVS across String & Bool plist representations
        #expect(UbiquitousKeyValueStoreAdapter.isEntitlementDeclared(
            in: ["HappyClawICloudKVSEnabled": "YES", "HappyClawICloudKVStoreIdentifier": "ABCDE12345.io.happyclaw.ios"],
            bundleIdentifier: bundleID
        ))
        #expect(UbiquitousKeyValueStoreAdapter.isEntitlementDeclared(
            in: ["HappyClawICloudKVSEnabled": "true", "HappyClawICloudKVStoreIdentifier": "ABCDE12345.io.happyclaw.ios"],
            bundleIdentifier: bundleID
        ))
        #expect(UbiquitousKeyValueStoreAdapter.isEntitlementDeclared(
            in: ["HappyClawICloudKVSEnabled": true, "HappyClawICloudKVStoreIdentifier": "ABCDE12345.io.happyclaw.ios"],
            bundleIdentifier: bundleID
        ))
    }

    @Test("本地草稿归一化与合并保留超 4000 字和超 20 条，写入 iCloud KVS 仍按上限裁剪")
    func localDraftNormalizationAndMergePreserveOverFourThousandCharsWhileKVSBoundsApply() throws {
        let now: TimeInterval = 2_000
        let longText = String(repeating: "长", count: 6_500)
        var drafts: [String: SyncedDraft] = [:]
        for idx in 0 ..< 25 {
            drafts["s-\(idx)"] = SyncedDraft(text: "draft-\(idx)", updatedAt: now - Double(30 - idx))
        }
        drafts["long"] = SyncedDraft(text: longText, updatedAt: now)
        drafts["blank"] = SyncedDraft(text: "  \n\t ", updatedAt: now)
        drafts["deleted"] = SyncedDraft(text: "stale", updatedAt: now - 10)
        let deletions = ["deleted": now - 5, "expired": now - CloudSyncEngine.deletionRetention - 1]

        let normalized = CloudSyncEngine.normalizeLocalDrafts(drafts: drafts, draftDeletions: deletions, now: now)
        #expect(normalized.drafts.count == 26)
        #expect(normalized.drafts["long"]?.text.count == 6_500)
        #expect(normalized.drafts["blank"] == nil)
        #expect(normalized.drafts["deleted"] == nil)
        #expect(normalized.draftDeletions["deleted"] == now - 5)
        #expect(normalized.draftDeletions["expired"] == nil)

        // KVS saveSnapshot still caps to 20 drafts and 4,000 characters, while mergePreservingLocalDrafts
        // keeps the full local 6,500-char text when remote only carries the same-timestamp KVS copy.
        let backing = InMemoryKeyValueCloudStore()
        let engine = CloudSyncEngine(store: backing)
        let localSnapshot = CloudSyncSnapshot(drafts: normalized.drafts, draftDeletions: normalized.draftDeletions)
        let savedRemote = engine.saveSnapshot(localSnapshot, now: now)
        #expect(savedRemote.drafts.count == CloudSyncEngine.maxDrafts)
        #expect(savedRemote.drafts["long"]?.text.count == CloudSyncEngine.maxDraftCharacters)

        let remoteWithNewerPeer = CloudSyncSnapshot(
            drafts: savedRemote.drafts.merging(["s-0": SyncedDraft(text: "peer-newer", updatedAt: now + 10)]) { _, r in r },
            draftDeletions: savedRemote.draftDeletions
        )
        let merged = CloudSyncEngine.mergePreservingLocalDrafts(local: localSnapshot, remote: remoteWithNewerPeer, now: now + 10)
        #expect(merged.drafts["long"]?.text == longText)
        #expect(merged.drafts["s-0"]?.text == "peer-newer")
        #expect(merged.drafts.count == 26)

        // Remote newer deletion tombstone removes the local >4,000-char draft.
        let remoteDeletedLong = CloudSyncSnapshot(draftDeletions: ["long": now + 20])
        let afterDelete = CloudSyncEngine.mergePreservingLocalDrafts(local: localSnapshot, remote: remoteDeletedLong, now: now + 20)
        #expect(afterDelete.drafts["long"] == nil)
        #expect(afterDelete.draftDeletions?["long"] == now + 20)

        // Local normalization enforces generous count and UTF-8 byte safety bounds (evicting oldest first).
        var oversized: [String: SyncedDraft] = [:]
        for idx in 0 ..< (CloudSyncEngine.maxLocalDrafts + 15) {
            oversized["k-\(idx)"] = SyncedDraft(text: "d-\(idx)", updatedAt: now + Double(idx))
        }
        let cappedCount = CloudSyncEngine.normalizeLocalDrafts(drafts: oversized, draftDeletions: [:], now: now)
        #expect(cappedCount.drafts.count == CloudSyncEngine.maxLocalDrafts)
        #expect(cappedCount.drafts["k-0"] == nil)
        #expect(cappedCount.drafts["k-\(CloudSyncEngine.maxLocalDrafts + 14)"] != nil)

        // Multi-draft UTF-8 byte budget stops strictly newest-first (never skips a newer draft to keep an older tiny one).
        let byteBudgetDrafts: [String: SyncedDraft] = [
            "newest": SyncedDraft(text: String(repeating: "a", count: 350_000), updatedAt: now + 30),
            "middle": SyncedDraft(text: String(repeating: "b", count: 250_000), updatedAt: now + 20),
            "oldest": SyncedDraft(text: "tiny", updatedAt: now + 10),
        ]
        let byteCapped = CloudSyncEngine.normalizeLocalDrafts(drafts: byteBudgetDrafts, draftDeletions: [:], now: now)
        #expect(byteCapped.drafts.keys.sorted() == ["newest"])

        // Single oversized multi-byte CJK draft truncates cleanly at a UTF-8 character boundary within budget.
        let hugeCJK = String(repeating: "汉", count: 200_000) // 600 KB UTF-8 > 512 KB cap
        let truncatedCJK = CloudSyncEngine.normalizeLocalDrafts(
            drafts: ["cjk": SyncedDraft(text: hugeCJK, updatedAt: now)],
            draftDeletions: [:],
            now: now
        )
        let keptCJK = try #require(truncatedCJK.drafts["cjk"]?.text)
        #expect(keptCJK.utf8.count <= CloudSyncEngine.maxLocalDraftsTotalUTF8Bytes)
        #expect(keptCJK.count > 160_000)

        // Single oversized draft whose bounded prefix is all whitespace is dropped instead of emitting a blank entry.
        let whitespacePrefixed = String(repeating: " ", count: CloudSyncEngine.maxLocalDraftsTotalUTF8Bytes + 10) + "tail"
        let blankFiltered = CloudSyncEngine.normalizeLocalDrafts(
            drafts: ["ws": SyncedDraft(text: whitespacePrefixed, updatedAt: now)],
            draftDeletions: [:],
            now: now
        )
        #expect(blankFiltered.drafts["ws"] == nil)
    }
}

extension CloudSyncTests {
    @Test("Draft owners follow the winning edit or deletion and are bounded by surviving keys")
    func draftOwners() throws {
        let legacy = try JSONDecoder().decode(CloudSyncSnapshot.self, from: Data("{}".utf8))
        #expect(legacy.draftOwnerUserIds == nil)
        let local = CloudSyncSnapshot(
            drafts: ["updated": SyncedDraft(text: "old", updatedAt: 1), "deleted": SyncedDraft(text: "draft", updatedAt: 2)],
            draftOwnerUserIds: ["updated": "first", "deleted": "first"]
        )
        let remote = CloudSyncSnapshot(
            drafts: ["updated": SyncedDraft(text: "new", updatedAt: 3)],
            draftDeletions: ["deleted": 4, "expired": -1_000_000_000],
            draftOwnerUserIds: ["updated": "second", "deleted": "second", "expired": "stale", "missing": "orphan"]
        )
        let encoded = try JSONEncoder().encode(remote)
        #expect(try JSONDecoder().decode(CloudSyncSnapshot.self, from: encoded) == remote)
        for merged in [
            CloudSyncEngine.merge(local: local, remote: remote, now: 5),
            CloudSyncEngine.mergePreservingLocalDrafts(local: local, remote: remote, now: 5),
        ] {
            #expect(merged.draftOwnerUserIds == ["updated": "second", "deleted": "second"])
            #expect(merged.drafts["deleted"] == nil)
            #expect(merged.draftDeletions?["deleted"] == 4)
        }
    }

    @Test("Device preferences can sync without normalizing protected remote drafts")
    func protectedDrafts() {
        let engine = CloudSyncEngine(store: InMemoryKeyValueCloudStore())
        let remote = CloudSyncSnapshot(
            drafts: ["foreign": SyncedDraft(text: String(repeating: "a", count: 5000))],
            draftDeletions: ["old": -1_000_000_000],
            draftOwnerUserIds: ["foreign": "alice", "old": "alice"]
        )
        let local = CloudSyncSnapshot(appearanceUpdatedAt: 5)
        engine.saveSnapshot(local, preservingDraftsFrom: remote, now: 5)
        let result = engine.loadRemoteSnapshot()
        #expect(result?.appearanceUpdatedAt == 5)
        #expect(result?.drafts == remote.drafts)
        #expect(result?.draftDeletions == remote.draftDeletions)
        #expect(result?.draftOwnerUserIds == remote.draftOwnerUserIds)
    }
}
