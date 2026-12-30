import Foundation
import HappyClawCore

/// Keep device preferences in the merge even when drafts are read-only.
/// Only admitted keys enter the timestamp comparison with local drafts.
@MainActor
struct OwnedCloudDrafts {
    let generation: UUID
    let owner: String?
    let prefix: String
    let remote: CloudSyncSnapshot?
    private let protected: CloudSyncSnapshot?

    init(store: AppStore, generation: UUID, original: CloudSyncSnapshot?) {
        self.generation = generation
        prefix = store.identityNamespace + "::"
        owner = store.ownership.verifiedUserId
        guard let original else {
            remote = nil
            protected = nil
            return
        }
        var admitted = original
        admitted.drafts = [:]
        admitted.draftDeletions = nil
        admitted.draftOwnerUserIds = nil
        var retained = original
        if let owner {
            let keys = Set(original.drafts.keys).union((original.draftDeletions ?? [:]).keys)
            // Process scoped keys first so only protected destination collisions
            // can prevent a matching unscoped draft from migrating.
            for key in keys.sorted(by: { Self.isScoped($0) && !Self.isScoped($1) }) {
                let scoped = Self.isScoped(key)
                guard !scoped || key.hasPrefix(prefix) else { continue }
                guard let recorded = original.draftOwnerUserIds?[key],
                      !recorded.isEmpty, recorded == owner else { continue }
                let target = scoped ? key : store.draftKey(key)
                guard scoped || (retained.drafts[target] == nil && retained.draftDeletions?[target] == nil) else { continue }
                if let draft = original.drafts[key], draft.updatedAt > (admitted.drafts[target]?.updatedAt ?? -.infinity) {
                    admitted.drafts[target] = draft
                }
                if let deleted = original.draftDeletions?[key] {
                    if admitted.draftDeletions == nil { admitted.draftDeletions = [:] }
                    let latest = max(deleted, admitted.draftDeletions?[target] ?? -.infinity)
                    admitted.draftDeletions?[target] = latest
                }
                retained.drafts[key] = nil
                retained.draftDeletions?[key] = nil
                retained.draftOwnerUserIds?[key] = nil
            }
        }
        remote = admitted
        protected = retained
    }

    static func isScoped(_ key: String) -> Bool {
        guard key.contains("::"), let prefix = key.components(separatedBy: "::").first else { return false }
        return prefix.utf8.count == 64 && prefix.utf8.allSatisfy {
            (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
        }
    }

    func save(_ merged: CloudSyncSnapshot, store: AppStore, now: TimeInterval) -> CloudSyncSnapshot? {
        var outgoing = merged
        outgoing.drafts = [:]
        outgoing.draftDeletions = nil
        outgoing.draftOwnerUserIds = nil
        if let owner {
            func writable(_ key: String) -> Bool {
                key.hasPrefix(prefix) && protected?.drafts[key] == nil && protected?.draftDeletions?[key] == nil
            }
            outgoing.drafts = merged.drafts.filter { writable($0.key) }
            outgoing.draftDeletions = merged.draftDeletions?.filter { writable($0.key) }
            var owners: [String: String] = [:]
            for key in outgoing.drafts.keys { owners[key] = owner }
            for key in (outgoing.draftDeletions ?? [:]).keys { owners[key] = owner }
            outgoing.draftOwnerUserIds = owners.isEmpty ? nil : owners
        }
        guard store.admitsIdentity(generation), store.ownership.verifiedUserId == owner else { return nil }
        let saved = store.cloudSyncEngine.saveSnapshot(outgoing, preservingDraftsFrom: protected, now: now)
        return store.admitsIdentity(generation) ? saved : nil
    }
}

extension AppStore {
    func ownedCloudDrafts(_ generation: UUID) -> OwnedCloudDrafts? {
        guard admitsIdentity(generation) else { return nil }
        let remote = cloudSyncEngine.loadRemoteSnapshot()
        guard admitsIdentity(generation) else { return nil }
        return OwnedCloudDrafts(store: self, generation: generation, original: remote)
    }

    func scheduleOwnedCloudMerge() {
        let generation = ownership.identityGeneration
        Task { @MainActor [weak self] in
            guard let self, self.admitsIdentity(generation) else { return }
            self.syncWithCloudNow(showFeedback: false)
        }
    }
}
