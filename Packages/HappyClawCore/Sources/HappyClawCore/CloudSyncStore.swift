import Foundation
import HappyClawKit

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

/// 由服务端结果维护的本地置顶缓存。保留旧类型与编码字段，升级后仍可读取本机已有记录。
public struct SyncedSessionPin: Codable, Sendable, Equatable {
    public let pinned: Bool
    public let pinnedAt: String?
    public let updatedAt: TimeInterval

    public init(pinned: Bool, pinnedAt: String?, updatedAt: TimeInterval = Date().timeIntervalSince1970) {
        self.pinned = pinned
        self.pinnedAt = pinned ? pinnedAt : nil
        self.updatedAt = updatedAt
    }

    /// 沿用旧缓存的 100 项上限；已置顶的记录优先于取消置顶的记录。
    public static func boundedLocalCache(_ pins: [String: SyncedSessionPin]) -> [String: SyncedSessionPin] {
        let kept = pins.sorted { lhs, rhs in
            if lhs.value.pinned != rhs.value.pinned { return lhs.value.pinned }
            if lhs.value.updatedAt != rhs.value.updatedAt { return lhs.value.updatedAt > rhs.value.updatedAt }
            return lhs.key < rhs.key
        }.prefix(100)
        var bounded: [String: SyncedSessionPin] = [:]
        for (key, pin) in kept { bounded[key] = pin }
        return bounded
    }
}

/// Client-side state eligible for iCloud KVS sync. Legacy `pinnedSessions` payloads are ignored.
/// Session pins, chat history, workspace files, and memory stay authoritative on the HappyClaw server.
public struct CloudSyncSnapshot: Codable, Sendable, Equatable {
    public var appearance: AppearancePreferences?
    public var appearanceUpdatedAt: TimeInterval
    public var bookmarks: [SavedServerBookmark]
    public var drafts: [String: SyncedDraft]
    public var draftDeletions: [String: TimeInterval]?
    public var draftOwnerUserIds: [String: String]?
    public var bookmarkDeletions: [String: TimeInterval]?
    public var lastWorkspaceJid: String?
    public var lastSessionId: String?
    public var selectionUpdatedAt: TimeInterval

    enum CodingKeys: String, CodingKey {
        case appearance
        case appearanceUpdatedAt
        case bookmarks
        case drafts
        case draftDeletions
        case draftOwnerUserIds
        case bookmarkDeletions
        case lastWorkspaceJid
        case lastSessionId
        case selectionUpdatedAt
    }

    public init(
        appearance: AppearancePreferences? = nil,
        appearanceUpdatedAt: TimeInterval = 0,
        bookmarks: [SavedServerBookmark] = [],
        drafts: [String: SyncedDraft] = [:],
        draftDeletions: [String: TimeInterval]? = nil,
        draftOwnerUserIds: [String: String]? = nil,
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
        self.draftOwnerUserIds = draftOwnerUserIds
        self.bookmarkDeletions = bookmarkDeletions
        self.lastWorkspaceJid = lastWorkspaceJid
        self.lastSessionId = lastSessionId
        self.selectionUpdatedAt = selectionUpdatedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.appearance = try c.decodeIfPresent(AppearancePreferences.self, forKey: .appearance)
        self.appearanceUpdatedAt = try c.decodeIfPresent(TimeInterval.self, forKey: .appearanceUpdatedAt) ?? 0
        self.bookmarks = try c.decodeIfPresent([SavedServerBookmark].self, forKey: .bookmarks) ?? []
        self.drafts = try c.decodeIfPresent([String: SyncedDraft].self, forKey: .drafts) ?? [:]
        self.draftDeletions = try c.decodeIfPresent([String: TimeInterval].self, forKey: .draftDeletions)
        self.draftOwnerUserIds = try c.decodeIfPresent([String: String].self, forKey: .draftOwnerUserIds)
        self.bookmarkDeletions = try c.decodeIfPresent([String: TimeInterval].self, forKey: .bookmarkDeletions)
        self.lastWorkspaceJid = try c.decodeIfPresent(String.self, forKey: .lastWorkspaceJid)
        self.lastSessionId = try c.decodeIfPresent(String.self, forKey: .lastSessionId)
        self.selectionUpdatedAt = try c.decodeIfPresent(TimeInterval.self, forKey: .selectionUpdatedAt) ?? 0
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
/// the app bundle explicitly declares iCloud KVS support (`HappyClawICloudKVSEnabled` truthy
/// in Info.plist, injected when `HAPPYCLAW_ICLOUD_KVS=YES` is enabled at project generation time)
/// AND resolves a Team-prefixed `HappyClawICloudKVStoreIdentifier` (`<TeamID>.<BundleID>`).
/// Calling `NSUbiquitousKeyValueStore.default` without a valid signed entitlement triggers an
/// OS_LOG_FAULT (`BUG IN CLIENT OF KVS`) in Simulator smoke audits and destabilizes builds.
public final class UbiquitousKeyValueStoreAdapter: KeyValueCloudStoring, @unchecked Sendable {
    private let store: NSUbiquitousKeyValueStore?
    public let isAvailable: Bool

    /// Strictly fail-closed entitlement gate: returns `true` ONLY when `HappyClawICloudKVSEnabled`
    /// is explicitly enabled AND `HappyClawICloudKVStoreIdentifier` resolves to a concrete
    /// `<TeamID>.<BundleID>` identifier matching `bundleIdentifier`.
    public static func isEntitlementDeclared(
        in infoDictionary: [String: Any]?,
        bundleIdentifier: String?
    ) -> Bool {
        guard let infoDictionary,
              HCInfoPlistFlag.isEnabled("HappyClawICloudKVSEnabled", in: infoDictionary),
              let rawKVStoreID = infoDictionary["HappyClawICloudKVStoreIdentifier"] as? String,
              let rawBundleID = bundleIdentifier else {
            return false
        }

        let trimmedStoreID = rawKVStoreID.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBundleID = rawBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedStoreID.isEmpty,
              !trimmedBundleID.isEmpty,
              !trimmedStoreID.contains("$("),
              trimmedStoreID.hasSuffix(".\(trimmedBundleID)") else {
            return false
        }

        let teamPrefix = trimmedStoreID.dropLast(trimmedBundleID.count + 1)
        guard !teamPrefix.isEmpty,
              !teamPrefix.contains("."),
              teamPrefix.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            return false
        }

        return true
    }

    public static var isEntitlementDeclaredInBundle: Bool {
        isEntitlementDeclared(
            in: Bundle.main.infoDictionary,
            bundleIdentifier: Bundle.main.bundleIdentifier
        )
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
    public static let maxLocalDrafts = 100
    /// Raw UTF-8 safety ceiling (512 KB) keeping JSON-encoded local drafts well under iOS's 4 MB CFPreferences limit
    /// even under worst-case JSON escaping expansion.
    public static let maxLocalDraftsTotalUTF8Bytes = 512_000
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
    public func saveSnapshot(_ snapshot: CloudSyncSnapshot, now: TimeInterval = Date().timeIntervalSince1970) -> CloudSyncSnapshot {
        saveSnapshot(snapshot, preservingDraftsFrom: nil, now: now)
    }

    /// Protected entries have already been stored by another identity. Apply
    /// size limits and tombstone expiry only to the outgoing owner's changes.
    @discardableResult
    public func saveSnapshot(
        _ snapshot: CloudSyncSnapshot, preservingDraftsFrom protected: CloudSyncSnapshot?, now: TimeInterval
    ) -> CloudSyncSnapshot {
        var normalized = Self.normalize(snapshot, now: now)
        if let protected {
            let slots = max(0, Self.maxDrafts - protected.drafts.count)
            let keep = normalized.drafts.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(slots)
            normalized.drafts = protected.drafts
            for (key, value) in keep { normalized.drafts[key] = value }
            if let deletions = protected.draftDeletions {
                normalized.draftDeletions = (normalized.draftDeletions ?? [:]).merging(deletions) { _, old in old }
            }
            var owners = normalized.draftOwnerUserIds?.filter {
                normalized.drafts[$0.key] != nil || normalized.draftDeletions?[$0.key] != nil
            }
            if let protectedOwners = protected.draftOwnerUserIds {
                owners = (owners ?? [:]).merging(protectedOwners) { _, old in old }
            }
            normalized.draftOwnerUserIds = owners
        }
        if let data = try? JSONEncoder().encode(normalized) {
            store.set(data, forKey: Self.snapshotKey)
            _ = store.synchronize()
        }
        return normalized
    }

    private static func mergedOwners(
        local: CloudSyncSnapshot, remote: CloudSyncSnapshot,
        drafts: [String: SyncedDraft], deletions: [String: TimeInterval]
    ) -> [String: String]? {
        guard local.draftOwnerUserIds != nil || remote.draftOwnerUserIds != nil else { return nil }
        var owners: [String: String] = [:]
        for key in Set(drafts.keys).union(deletions.keys) {
            let remoteWins: Bool
            if (deletions[key] ?? -.infinity) >= (drafts[key]?.updatedAt ?? -.infinity) {
                remoteWins = (remote.draftDeletions?[key] ?? -.infinity) > (local.draftDeletions?[key] ?? -.infinity)
            } else {
                remoteWins = (remote.drafts[key]?.updatedAt ?? -.infinity) > (local.drafts[key]?.updatedAt ?? -.infinity)
            }
            owners[key] = (remoteWins ? remote : local).draftOwnerUserIds?[key]
        }
        return owners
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
                draftOwnerUserIds: mergedOwners(local: local, remote: remote, drafts: mergedDrafts, deletions: draftDeletions),
                bookmarkDeletions: bookmarkDeletions,
                lastWorkspaceJid: useRemoteSelection ? remote.lastWorkspaceJid : local.lastWorkspaceJid,
                lastSessionId: useRemoteSelection ? remote.lastSessionId : local.lastSessionId,
                selectionUpdatedAt: max(local.selectionUpdatedAt, remote.selectionUpdatedAt)
            ),
            now: now
        )
    }

    /// Normalizes local drafts without applying iCloud KVS 4,000-character or 20-entry caps so long
    /// local drafts are preserved intact, while still enforcing generous local safety bounds well below
    /// iOS's 4 MB CFPreferences limit (evicting oldest drafts first if exceeded).
    public static func normalizeLocalDrafts(
        drafts: [String: SyncedDraft],
        draftDeletions: [String: TimeInterval],
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> (drafts: [String: SyncedDraft], draftDeletions: [String: TimeInterval]) {
        let sorted = drafts
            .filter {
                !$0.value.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    && $0.value.updatedAt > (draftDeletions[$0.key] ?? -.infinity)
            }
            .sorted {
                if $0.value.updatedAt != $1.value.updatedAt {
                    return $0.value.updatedAt > $1.value.updatedAt
                }
                return $0.key < $1.key
            }
            .prefix(maxLocalDrafts)

        var keptDrafts: [String: SyncedDraft] = [:]
        var usedBytes = 0
        for (key, draft) in sorted {
            let entryBytes = key.utf8.count + draft.text.utf8.count
            if !keptDrafts.isEmpty && usedBytes + entryBytes > maxLocalDraftsTotalUTF8Bytes {
                break
            }
            if entryBytes > maxLocalDraftsTotalUTF8Bytes {
                let budget = max(0, maxLocalDraftsTotalUTF8Bytes - key.utf8.count)
                var end = draft.text.utf8.index(draft.text.startIndex, offsetBy: budget, limitedBy: draft.text.endIndex) ?? draft.text.endIndex
                while end > draft.text.startIndex && end.samePosition(in: draft.text) == nil {
                    end = draft.text.utf8.index(before: end)
                }
                let boundedText = String(draft.text[..<end])
                guard !boundedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                keptDrafts[key] = SyncedDraft(text: boundedText, updatedAt: draft.updatedAt)
                usedBytes += key.utf8.count + boundedText.utf8.count
            } else {
                keptDrafts[key] = draft
                usedBytes += entryBytes
            }
        }
        let keptDeletions = draftDeletions.filter { $0.value >= now - deletionRetention }
        return (keptDrafts, keptDeletions)
    }

    /// Merges local and remote snapshots with LWW semantics while preserving full (untruncated)
    /// local draft text whenever the local draft is at least as recent as the remote copy.
    /// Callers writing back to iCloud KVS still pass the result through `saveSnapshot` (which runs
    /// `normalize` for KVS size bounds).
    public static func mergePreservingLocalDrafts(
        local: CloudSyncSnapshot,
        remote: CloudSyncSnapshot,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> CloudSyncSnapshot {
        let base = merge(local: local, remote: remote, now: now)
        let allDeletions = (local.draftDeletions ?? [:]).merging(remote.draftDeletions ?? [:], uniquingKeysWith: max)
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
        let localNormalized = normalizeLocalDrafts(drafts: mergedDrafts, draftDeletions: allDeletions, now: now)
        return CloudSyncSnapshot(
            appearance: base.appearance,
            appearanceUpdatedAt: base.appearanceUpdatedAt,
            bookmarks: base.bookmarks,
            drafts: localNormalized.drafts,
            draftDeletions: localNormalized.draftDeletions,
            draftOwnerUserIds: mergedOwners(local: local, remote: remote,
                drafts: localNormalized.drafts, deletions: localNormalized.draftDeletions),
            bookmarkDeletions: base.bookmarkDeletions,
            lastWorkspaceJid: base.lastWorkspaceJid,
            lastSessionId: base.lastSessionId,
            selectionUpdatedAt: base.selectionUpdatedAt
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

        let deletions = snapshot.draftDeletions?.filter { $0.value >= now - deletionRetention }
        return CloudSyncSnapshot(
            appearance: snapshot.appearance,
            appearanceUpdatedAt: snapshot.appearanceUpdatedAt,
            bookmarks: Array(sortedBookmarks),
            drafts: boundedDrafts,
            // Apply deletions above before expiring their tombstones, so stale values
            // in this same snapshot do not reappear during normalization.
            draftDeletions: deletions,
            draftOwnerUserIds: snapshot.draftOwnerUserIds?.filter { boundedDrafts[$0.key] != nil || deletions?[$0.key] != nil },
            bookmarkDeletions: snapshot.bookmarkDeletions?.filter { $0.value >= now - deletionRetention },
            lastWorkspaceJid: snapshot.lastWorkspaceJid,
            lastSessionId: snapshot.lastSessionId,
            selectionUpdatedAt: snapshot.selectionUpdatedAt
        )
    }
}
