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

    @Test("CloudSyncSnapshot decodes legacy JSON without pinnedSessions and merges session pins LWW")
    func sessionPinsMergeAndLegacyDecode() throws {
        // 1. Legacy JSON without `pinnedSessions` decodes cleanly with empty map
        let legacyJSON = #"{"appearanceUpdatedAt":10,"bookmarks":[],"drafts":{},"selectionUpdatedAt":5}"#
        let legacy = try JSONDecoder().decode(CloudSyncSnapshot.self, from: Data(legacyJSON.utf8))
        #expect(legacy.pinnedSessions.isEmpty)

        // 2. Per-session LWW merge preserves newer pin and newer unpin tombstones
        let local = CloudSyncSnapshot(
            pinnedSessions: [
                "web:a#agent:s1": SyncedSessionPin(pinned: true, pinnedAt: "2026-12-06T01:00:00Z", updatedAt: 100),
                "web:a#agent:s2": SyncedSessionPin(pinned: true, pinnedAt: "2026-12-06T02:00:00Z", updatedAt: 200),
            ]
        )
        let remote = CloudSyncSnapshot(
            pinnedSessions: [
                "web:a#agent:s1": SyncedSessionPin(pinned: false, pinnedAt: nil, updatedAt: 150),
                "web:b#agent:s3": SyncedSessionPin(pinned: true, pinnedAt: "2026-12-06T03:00:00Z", updatedAt: 180),
            ]
        )
        let merged = CloudSyncEngine.merge(local: local, remote: remote)
        #expect(merged.pinnedSessions["web:a#agent:s1"]?.pinned == false)
        #expect(merged.pinnedSessions["web:a#agent:s2"]?.pinned == true)
        #expect(merged.pinnedSessions["web:b#agent:s3"]?.pinned == true)
    }
}

extension CloudSyncTests {
    @Test("Pin rollback and draft/bookmark deletion tombstones survive Codable and a stale device merge")
    func pinAndDraftTombstonesCoexistAfterPersistence() throws {
        let now = Date().timeIntervalSince1970
        let pinKey = "alice::web:home#agent:s1"
        let key = "alice::web:home#agent:s2"
        let backing = InMemoryKeyValueCloudStore()
        let engine = CloudSyncEngine(store: backing)
        let local = CloudSyncSnapshot(
            draftDeletions: [key: now],
            bookmarkDeletions: ["https://a.example.com": now],
            pinnedSessions: [pinKey: SyncedSessionPin(pinned: false, pinnedAt: nil, updatedAt: now)]
        )
        engine.saveSnapshot(local)
        let reloaded = try #require(engine.loadRemoteSnapshot())
        #expect(reloaded == local)
        let stale = CloudSyncSnapshot(
            bookmarks: [SavedServerBookmark(serverURL: "https://a.example.com", username: "alice", lastUsedAt: now - 10)],
            drafts: [key: SyncedDraft(text: "deleted draft", updatedAt: now - 10)],
            pinnedSessions: [pinKey: SyncedSessionPin(pinned: true, pinnedAt: "old", updatedAt: now - 10)]
        )
        let merged = CloudSyncEngine.merge(local: reloaded, remote: stale, now: now)
        #expect(merged.drafts.isEmpty)
        #expect(merged.bookmarks.isEmpty)
        #expect(merged.pinnedSessions[pinKey]?.pinned == false)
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
}
