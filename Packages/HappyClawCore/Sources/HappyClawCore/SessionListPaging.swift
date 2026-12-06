import Foundation
import HappyClawKit

/// Server-side paging state of one workspace's session list.
/// A workspace without a state holds its complete list (bundled response, cache, demo, old server).
public struct SessionPageState: Equatable, Sendable {
    public var total: Int
    public var hasMore: Bool

    public init(total: Int, hasMore: Bool) {
        self.total = total
        self.hasMore = hasMore
    }
}

/// Pure paging rules for `GET /api/groups/:jid/agents?limit&offset`.
/// The server orders pinned sessions first, then by last activity; pages are fetched by offset.
public enum SessionListPaging {
    /// First-screen page size per workspace.
    public static let pageSize = 50
    /// The server clamps `limit` to 1...200.
    public static let maxPageSize = 200
    /// Re-request a few already-loaded rows so a session moving up between pages is not skipped.
    public static let overlap = 2
    /// Upper bound on round trips for one "load everything up to N" request.
    public static let maxPagesPerLoad = 50

    /// Interprets one response. Returns `nil` state when the workspace list is complete.
    /// An old server ignores `limit` and returns everything: more rows than requested means complete.
    public static func interpret(
        _ page: HappyClawAPIClient.SessionsPage,
        limit: Int,
        offset: Int
    ) -> (sessions: [SessionInfo], state: SessionPageState?) {
        if page.sessions.count > limit || !page.hasMore {
            return (page.sessions, nil)
        }
        let total = max(page.total, offset + page.sessions.count + 1)
        return (page.sessions, SessionPageState(total: total, hasMore: true))
    }

    /// Limit for refreshing a list that already shows `loadedCount` rows, so a refresh never shrinks it.
    public static func refreshLimit(loadedCount: Int) -> Int {
        min(maxPageSize, max(pageSize, loadedCount))
    }

    public static func nextOffset(loadedCount: Int) -> Int {
        max(0, loadedCount - overlap)
    }

    /// Union by id (incoming rows win), in server order.
    public static func merge(_ existing: [SessionInfo], _ incoming: [SessionInfo]) -> [SessionInfo] {
        var byId: [String: SessionInfo] = [:]
        byId.reserveCapacity(existing.count + incoming.count)
        for session in existing { byId[session.id] = session }
        for session in incoming { byId[session.id] = session }
        return SessionOrdering.sort(Array(byId.values))
    }

    /// Rows the server still has beyond the loaded ones (at least 1 while it reports more).
    public static func unloadedCount(loadedCount: Int, state: SessionPageState?) -> Int {
        guard let state, state.hasMore else { return 0 }
        return max(1, state.total - loadedCount)
    }

    /// Order of the unified conversation feed: pinned first (latest pin first),
    /// then most recent activity, then id.
    public static func feedPrecedes(_ lhs: SessionInfo, _ rhs: SessionInfo) -> Bool {
        if lhs.isPinned != rhs.isPinned {
            return lhs.isPinned
        }
        if lhs.isPinned && rhs.isPinned {
            let lp = lhs.pinnedAt ?? ""
            let rp = rhs.pinnedAt ?? ""
            if lp != rp { return lp > rp }
        }
        let lt = lhs.lastActiveAt ?? lhs.createdAt
        let rt = rhs.lastActiveAt ?? rhs.createdAt
        if lt != rt { return lt > rt }
        return lhs.id < rhs.id
    }

    /// The feed row up to which every workspace is fully loaded.
    ///
    /// For each workspace that still has server pages, its last loaded row (in feed order) bounds what
    /// we know; rows after the earliest such bound might be preceded by unloaded sessions, so the feed
    /// must stop there. Returns `nil` when nothing in scope has more pages.
    public static func feedFrontier(
        loaded: [String: [SessionInfo]],
        states: [String: SessionPageState],
        in workspaceJids: [String]
    ) -> (workspaceJid: String, session: SessionInfo)? {
        var frontier: (workspaceJid: String, session: SessionInfo)?
        for jid in workspaceJids {
            guard states[jid]?.hasMore == true, let sessions = loaded[jid] else { continue }
            guard var last = sessions.first else { continue }
            for session in sessions.dropFirst() where feedPrecedes(last, session) {
                last = session
            }
            if let current = frontier, !feedPrecedes(last, current.session) {
                continue
            }
            frontier = (jid, last)
        }
        return frontier
    }

    /// Whether a feed row is safe to show given the frontier (rows at or before it).
    public static func isWithinFrontier(_ session: SessionInfo, frontier: SessionInfo?) -> Bool {
        guard let frontier else { return true }
        return !feedPrecedes(frontier, session)
    }
}
