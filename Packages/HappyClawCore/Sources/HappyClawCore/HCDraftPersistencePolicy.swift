import Foundation

/// RFC-0003 P0-2: composer drafts are written to UserDefaults at most once per pause in typing,
/// not on every keystroke. Each local write normalizes every draft and JSON-encodes them all;
/// doing that per keystroke put an O(drafts) encode plus a defaults write on the typing path.
/// The pending write is flushed when the app goes to the background, when the account session
/// tears down, and whenever something calls `saveLocalDrafts()` directly (sending, switching
/// sessions, cloud merge), so no draft written before those points is lost.
public enum HCDraftPersistencePolicy {
    public static let localWriteDelay: Duration = .milliseconds(300)

    /// Returns a timestamp strictly greater than any existing draft or deletion tombstone for the
    /// same key, preventing same-millisecond or minor clock-skew rewrites from being dropped by
    /// `updatedAt > draftDeletions[key]` during normalization.
    public static func nextMonotonicTimestamp(
        now: TimeInterval,
        existingUpdatedAt: TimeInterval?,
        deletionTimestamp: TimeInterval?
    ) -> TimeInterval {
        let floor = max(existingUpdatedAt ?? -.infinity, deletionTimestamp ?? -.infinity)
        return max(now, floor.isFinite ? floor + 0.001 : -.infinity)
    }

    /// Computes the set of scoped draft keys whose effective value changed because of a remote
    /// snapshot (newer remote draft or newer remote deletion tombstone), excluding local-only
    /// truncation or capacity eviction so live composers are never clobbered by local bounds.
    public static func remoteChangedDraftKeys(
        localDrafts: [String: SyncedDraft],
        localDeletions: [String: TimeInterval],
        remoteDrafts: [String: SyncedDraft],
        remoteDeletions: [String: TimeInterval]
    ) -> Set<String> {
        let allDeletions = localDeletions.merging(remoteDeletions, uniquingKeysWith: max)
        var changed = Set<String>()
        for (key, remoteDraft) in remoteDrafts
        where remoteDraft.updatedAt > (localDrafts[key]?.updatedAt ?? -.infinity)
            && remoteDraft.updatedAt > (allDeletions[key] ?? -.infinity) {
            changed.insert(key)
        }
        for (key, remoteDel) in remoteDeletions
        where localDrafts[key].map({ remoteDel >= $0.updatedAt }) ?? false {
            changed.insert(key)
        }
        return changed
    }
}
