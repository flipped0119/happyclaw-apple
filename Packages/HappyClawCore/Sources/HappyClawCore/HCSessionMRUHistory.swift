import Foundation
import HappyClawKit

/// Value-type pointer to a concrete session inside a workspace.
public struct HCSessionReference: Hashable, Sendable, Equatable, Codable {
    public let workspaceJid: String
    public let sessionId: String

    public init(workspaceJid: String, sessionId: String) {
        self.workspaceJid = workspaceJid
        self.sessionId = sessionId
    }

    public var runtimeKey: String {
        SessionAddress.runtimeJid(workspaceJid: workspaceJid, sessionId: sessionId)
    }

    fileprivate var isValidNonEmpty: Bool {
        !workspaceJid.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !sessionId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Bounded cross-workspace Most-Recently-Used (MRU) session history stack (FLP-500).
///
/// Index `0` is always the most recently visited session. Pure value type so callers can
/// test deduplication, capacity eviction, A ⇄ B round-trip toggling, and deleted-session
/// filtering deterministically without UI or store dependencies.
public struct HCSessionMRUHistory: Equatable, Sendable {
    public static let defaultMaxEntries: Int = 20

    public let maxEntries: Int
    public private(set) var entries: [HCSessionReference]

    public init(
        maxEntries: Int = defaultMaxEntries,
        entries: [HCSessionReference] = []
    ) {
        let clampedCap = max(1, maxEntries)
        self.maxEntries = clampedCap
        var seen: Set<HCSessionReference> = []
        var normalized: [HCSessionReference] = []
        normalized.reserveCapacity(min(entries.count, clampedCap))
        for entry in entries where entry.isValidNonEmpty {
            if seen.insert(entry).inserted {
                normalized.append(entry)
                if normalized.count == clampedCap { break }
            }
        }
        self.entries = normalized
    }

    /// Records a visit to `(workspaceJid, sessionId)` by moving it to the top of the MRU stack.
    /// Empty or whitespace-only identifiers are ignored. Returns `true` if the stack changed.
    @discardableResult
    public mutating func record(workspaceJid: String, sessionId: String) -> Bool {
        let ref = HCSessionReference(workspaceJid: workspaceJid, sessionId: sessionId)
        guard ref.isValidNonEmpty else { return false }
        if entries.first == ref { return false }
        entries.removeAll { $0 == ref }
        entries.insert(ref, at: 0)
        if entries.count > maxEntries {
            entries.removeLast(entries.count - maxEntries)
        }
        return true
    }

    /// Removes a specific session (for example after deletion).
    @discardableResult
    public mutating func remove(workspaceJid: String, sessionId: String) -> Bool {
        let ref = HCSessionReference(workspaceJid: workspaceJid, sessionId: sessionId)
        let before = entries.count
        entries.removeAll { $0 == ref }
        return entries.count != before
    }

    /// Removes all sessions belonging to a deleted workspace.
    @discardableResult
    public mutating func removeWorkspace(_ workspaceJid: String) -> Bool {
        let before = entries.count
        entries.removeAll { $0.workspaceJid == workspaceJid }
        return entries.count != before
    }

    /// Drops any entries rejected by `isValid`.
    @discardableResult
    public mutating func prune(where isValid: (HCSessionReference) -> Bool) -> Bool {
        let before = entries.count
        entries.removeAll { !isValid($0) }
        return entries.count != before
    }

    /// Returns the immediate prior session (excluding `current`), enabling instant A ⇄ B toggle.
    /// Deleted or missing sessions are skipped when `isValid` is provided.
    public func previousSession(
        excludingCurrent current: HCSessionReference?,
        isValid: ((HCSessionReference) -> Bool)? = nil
    ) -> HCSessionReference? {
        entries.first { entry in
            entry != current && (isValid?(entry) ?? true)
        }
    }

    /// Returns up to `limit` recently visited sessions in reverse-chronological order,
    /// excluding `current` and any entries rejected by `isValid`.
    public func recentSessions(
        excludingCurrent current: HCSessionReference?,
        limit: Int,
        isValid: ((HCSessionReference) -> Bool)? = nil
    ) -> [HCSessionReference] {
        guard limit > 0 else { return [] }
        var result: [HCSessionReference] = []
        result.reserveCapacity(min(limit, entries.count))
        for entry in entries {
            guard entry != current else { continue }
            if let isValid, !isValid(entry) { continue }
            result.append(entry)
            if result.count == limit { break }
        }
        return result
    }
}
