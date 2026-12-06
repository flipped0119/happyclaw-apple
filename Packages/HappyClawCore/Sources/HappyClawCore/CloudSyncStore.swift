import Foundation

/// Lightweight server bookmark synced across the user's Apple devices via iCloud KVS.
/// Never stores passwords or tokens (credentials stay exclusively in Keychain).
public struct SavedServerBookmark: Codable, Sendable, Equatable, Identifiable, Hashable {
    public var id: String { serverURL.lowercased() }
    public let serverURL: String
    public let username: String
    public let lastUsedAt: TimeInterval

    public init(serverURL: String, username: String, lastUsedAt: TimeInterval = Date().timeIntervalSince1970) {
        self.serverURL = serverURL
        self.username = username
        self.lastUsedAt = lastUsedAt
    }

    public var displayHost: String {
        URL(string: serverURL)?.host ?? serverURL
    }
}

/// Unsent composer draft for a single session, bounded to stay well within iCloud KVS limits.
public struct SyncedDraft: Codable, Sendable, Equatable {
    public let text: String
    public let updatedAt: TimeInterval

    public init(text: String, updatedAt: TimeInterval = Date().timeIntervalSince1970) {
        self.text = text
        self.updatedAt = updatedAt
    }
}

/// Client-side state eligible for iCloud KVS sync.
/// Chat history, workspace files, and memory remain authoritative on the self-hosted HappyClaw server
/// and are intentionally never mirrored to iCloud.
public struct CloudSyncSnapshot: Codable, Sendable, Equatable {
    public var appearance: AppearancePreferences?
    public var appearanceUpdatedAt: TimeInterval
    public var bookmarks: [SavedServerBookmark]
    public var drafts: [String: SyncedDraft]
    public var draftDeletions: [String: TimeInterval]?
    public var bookmarkDeletions: [String: TimeInterval]?
    public var lastWorkspaceJid: String?
    public var lastSessionId: String?
    public var selectionUpdatedAt: TimeInterval

    public init(
        appearance: AppearancePreferences? = nil,
        appearanceUpdatedAt: TimeInterval = 0,
        bookmarks: [SavedServerBookmark] = [],
        drafts: [String: SyncedDraft] = [:],
        draftDeletions: [String: TimeInterval]? = nil,
        bookmarkDeletions: [String: TimeInterval]? = nil,
        lastWorkspaceJid: String? = nil,
        lastSessionId: String? = nil,
        selectionUpdatedAt: TimeInterval = 0
    ) {
        self.appearance = appearance
        self.appearanceUpdatedAt = appearanceUpdatedAt
        self.bookmarks = bookmarks
        self.drafts = drafts
        self.draftDeletions = draftDeletions
        self.bookmarkDeletions = bookmarkDeletions
        self.lastWorkspaceJid = lastWorkspaceJid
        self.lastSessionId = lastSessionId
        self.selectionUpdatedAt = selectionUpdatedAt
    }
}

public protocol KeyValueCloudStoring: Sendable {
    var isAvailable: Bool { get }
    func data(forKey key: String) -> Data?
    func set(_ data: Data?, forKey key: String)
    @discardableResult
    func synchronize() -> Bool
}

public extension KeyValueCloudStoring {
    var isAvailable: Bool { true }
}

/// Safe wrapper around `NSUbiquitousKeyValueStore` that NEVER touches `.default` unless
/// the app bundle explicitly declares iCloud KVS support (`HappyClawICloudKVSEnabled = true`
/// in Info.plist, injected when `ENABLE_ICLOUD_KVS=1` is enabled at build time).
/// Calling `NSUbiquitousKeyValueStore.default` without the entitlement triggers an OS_LOG_FAULT
/// (`BUG IN CLIENT OF KVS`) and destabilizes TestFlight builds on real iOS devices.
public final class UbiquitousKeyValueStoreAdapter: KeyValueCloudStoring, @unchecked Sendable {
    private let store: NSUbiquitousKeyValueStore?
    public let isAvailable: Bool

    public static var isEntitlementDeclaredInBundle: Bool {
        (Bundle.main.object(forInfoDictionaryKey: "HappyClawICloudKVSEnabled") as? Bool) == true
    }

    public init(store: NSUbiquitousKeyValueStore? = nil) {
        if let explicit = store {
            self.store = explicit
            self.isAvailable = true
        } else if Self.isEntitlementDeclaredInBundle {
            self.store = NSUbiquitousKeyValueStore.default
            self.isAvailable = true
        } else {
            self.store = nil
            self.isAvailable = false
        }
    }

    public func data(forKey key: String) -> Data? {
        store?.data(forKey: key)
    }

    public func set(_ data: Data?, forKey key: String) {
        guard let store else { return }
        if let data {
            store.set(data, forKey: key)
        } else {
            store.removeObject(forKey: key)
        }
    }

    @discardableResult
    public func synchronize() -> Bool {
        store?.synchronize() ?? false
    }
}

public final class InMemoryKeyValueCloudStore: KeyValueCloudStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private var syncCount = 0

    public init() {}

    public func data(forKey key: String) -> Data? {
        lock.withLock { storage[key] }
    }

    public func set(_ data: Data?, forKey key: String) {
        lock.withLock {
            if let data {
                storage[key] = data
            } else {
                storage.removeValue(forKey: key)
            }
        }
    }

    @discardableResult
    public func synchronize() -> Bool {
        lock.withLock {
            syncCount += 1
            return true
        }
    }

    public var currentSyncCount: Int {
        lock.withLock { syncCount }
    }
}

/// Pure, last-write-wins merge and persistence engine for `CloudSyncSnapshot`.
public struct CloudSyncEngine: Sendable {
    public static let snapshotKey = "happyclaw.ios.cloud_sync.v1"
    public static let maxBookmarks = 12
    public static let maxDrafts = 20
    public static let maxDraftCharacters = 4_000
    public static let deletionRetention: TimeInterval = 30 * 24 * 60 * 60

    private let store: any KeyValueCloudStoring

    public var isAvailable: Bool {
        store.isAvailable
    }

    public init(store: any KeyValueCloudStoring = UbiquitousKeyValueStoreAdapter()) {
        self.store = store
    }

    public func loadRemoteSnapshot() -> CloudSyncSnapshot? {
        _ = store.synchronize()
        guard let data = store.data(forKey: Self.snapshotKey) else { return nil }
        return try? JSONDecoder().decode(CloudSyncSnapshot.self, from: data)
    }

    @discardableResult
    public func saveSnapshot(_ snapshot: CloudSyncSnapshot) -> CloudSyncSnapshot {
        let normalized = Self.normalize(snapshot)
        if let data = try? JSONEncoder().encode(normalized) {
            store.set(data, forKey: Self.snapshotKey)
            _ = store.synchronize()
        }
        return normalized
    }

    /// Merges local and remote snapshots using per-field last-write-wins timestamps
    /// so an older device coming online never overwrites newer changes.
    public static func merge(local: CloudSyncSnapshot, remote: CloudSyncSnapshot, now: TimeInterval = Date().timeIntervalSince1970) -> CloudSyncSnapshot {
        let appearance: AppearancePreferences?
        let appearanceUpdatedAt: TimeInterval
        if remote.appearanceUpdatedAt > local.appearanceUpdatedAt, let remoteAppearance = remote.appearance {
            appearance = remoteAppearance
            appearanceUpdatedAt = remote.appearanceUpdatedAt
        } else if let localAppearance = local.appearance {
            appearance = localAppearance
            appearanceUpdatedAt = local.appearanceUpdatedAt
        } else {
            appearance = remote.appearance
            appearanceUpdatedAt = remote.appearanceUpdatedAt
        }

        // Merge bookmarks by normalized server URL keeping newest `lastUsedAt`.
        var bookmarkByURL: [String: SavedServerBookmark] = [:]
        for item in local.bookmarks + remote.bookmarks {
            let key = item.serverURL.lowercased()
            if let existing = bookmarkByURL[key] {
                if item.lastUsedAt >= existing.lastUsedAt {
                    bookmarkByURL[key] = item
                }
            } else {
                bookmarkByURL[key] = item
            }
        }

        // Merge per-session drafts by timestamp.
        var mergedDrafts = local.drafts
        for (sessionKey, remoteDraft) in remote.drafts {
            if let localDraft = mergedDrafts[sessionKey] {
                if remoteDraft.updatedAt > localDraft.updatedAt {
                    mergedDrafts[sessionKey] = remoteDraft
                }
            } else {
                mergedDrafts[sessionKey] = remoteDraft
            }
        }

        let draftDeletions = (local.draftDeletions ?? [:]).merging(remote.draftDeletions ?? [:], uniquingKeysWith: max)
        let bookmarkDeletions = (local.bookmarkDeletions ?? [:]).merging(remote.bookmarkDeletions ?? [:], uniquingKeysWith: max)
        let useRemoteSelection = remote.selectionUpdatedAt > local.selectionUpdatedAt
        return normalize(
            CloudSyncSnapshot(
                appearance: appearance,
                appearanceUpdatedAt: appearanceUpdatedAt,
                bookmarks: Array(bookmarkByURL.values),
                drafts: mergedDrafts,
                draftDeletions: draftDeletions,
                bookmarkDeletions: bookmarkDeletions,
                lastWorkspaceJid: useRemoteSelection ? remote.lastWorkspaceJid : local.lastWorkspaceJid,
                lastSessionId: useRemoteSelection ? remote.lastSessionId : local.lastSessionId,
                selectionUpdatedAt: max(local.selectionUpdatedAt, remote.selectionUpdatedAt)
            ),
            now: now
        )
    }

    public static func normalize(_ snapshot: CloudSyncSnapshot, now: TimeInterval = Date().timeIntervalSince1970) -> CloudSyncSnapshot {
        let sortedBookmarks = snapshot.bookmarks
            .filter { $0.lastUsedAt > (snapshot.bookmarkDeletions?[$0.id] ?? -.infinity) }
            .sorted { $0.lastUsedAt > $1.lastUsedAt }
            .prefix(maxBookmarks)

        let keptDrafts = snapshot.drafts
            .filter { !$0.value.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && $0.value.updatedAt > (snapshot.draftDeletions?[$0.key] ?? -.infinity) }
            .sorted { $0.value.updatedAt > $1.value.updatedAt }
            .prefix(maxDrafts)

        var boundedDrafts: [String: SyncedDraft] = [:]
        for (key, draft) in keptDrafts {
            let text = draft.text.count > maxDraftCharacters
                ? String(draft.text.prefix(maxDraftCharacters))
                : draft.text
            boundedDrafts[key] = SyncedDraft(text: text, updatedAt: draft.updatedAt)
        }

        return CloudSyncSnapshot(
            appearance: snapshot.appearance,
            appearanceUpdatedAt: snapshot.appearanceUpdatedAt,
            bookmarks: Array(sortedBookmarks),
            drafts: boundedDrafts,
            // Apply deletions above before expiring their tombstones, so stale values
            // in this same snapshot do not reappear during normalization.
            draftDeletions: snapshot.draftDeletions?.filter { $0.value >= now - deletionRetention },
            bookmarkDeletions: snapshot.bookmarkDeletions?.filter { $0.value >= now - deletionRetention },
            lastWorkspaceJid: snapshot.lastWorkspaceJid,
            lastSessionId: snapshot.lastSessionId,
            selectionUpdatedAt: snapshot.selectionUpdatedAt
        )
    }
}
