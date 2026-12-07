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

    /// Interprets one workspace of a bundled `GET /api/groups?include_sessions=1&sessions_limit=N`
    /// response (the first page of `/agents`). Returns `nil` state when the list is complete:
    /// no paging metadata (no limit requested, or an older server bundling everything), the
    /// server reports no more rows, or it returned more rows than the limit it reported.
    public static func interpretBundled(
        sessions: [SessionInfo],
        page: HappyClawAPIClient.BundledSessionPage?
    ) -> SessionPageState? {
        guard let page, page.hasMore else { return nil }
        if let limit = page.limit, sessions.count > limit { return nil }
        return SessionPageState(total: max(page.total, sessions.count + 1), hasMore: true)
    }

    /// Limit for one refresh request covering the `browsedCount` rows the user paged to (one page minimum,
    /// one request maximum). Rows past it are kept by `mergeRefreshedHead`, not re-fetched.
    public static func refreshLimit(loadedCount browsedCount: Int) -> Int {
        min(maxPageSize, max(pageSize, browsedCount))
    }

    /// Merges a refreshed head window (the first rows in server order) into the current list.
    ///
    /// - A complete head (`headState == nil`) replaces the list, which also drops deleted sessions.
    /// - Otherwise rows of `current` that sort after the head's last row are the loaded tail and stay;
    ///   rows inside the head's range that the server no longer returns are gone and are dropped.
    /// - `keepTail == false` (the list did not come from paging in this run, e.g. restored from the disk
    ///   cache) replaces the list with the head, so unverified rows are not kept past it.
    public static func mergeRefreshedHead(
        current: [SessionInfo],
        head: [SessionInfo],
        headState: SessionPageState?,
        keepTail: Bool,
        order: SessionOrdering.Order = SessionOrdering.Order()
    ) -> [SessionInfo] {
        guard headState != nil, keepTail, var boundary = head.first else { return head }
        for session in head.dropFirst() where order.precedes(boundary, session) {
            boundary = session
        }
        let headIds = Set(head.map(\.id))
        let tail = current.filter { !headIds.contains($0.id) && order.precedes(boundary, $0) }
        guard !tail.isEmpty else { return head }
        return SessionOrdering.sort(head + tail)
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

    /// The feed row up to which every workspace is fully loaded.
    ///
    /// For each workspace that still has server pages, its last loaded row (in feed order) bounds what
    /// we know; rows after the earliest such bound might be preceded by unloaded sessions, so the feed
    /// must stop there. Returns `nil` when nothing in scope has more pages.
    ///
    /// Comparisons use the server's own order (`SessionOrdering`: pinned first, then activity instant),
    /// not the display order, because that is the order pages are cut in.
    public static func feedFrontier(
        loaded: [String: [SessionInfo]],
        states: [String: SessionPageState],
        in workspaceJids: [String],
        order: SessionOrdering.Order = SessionOrdering.Order()
    ) -> (workspaceJid: String, session: SessionInfo)? {
        var frontier: (workspaceJid: String, session: SessionInfo)?
        for jid in workspaceJids {
            guard states[jid]?.hasMore == true, let sessions = loaded[jid] else { continue }
            guard var last = sessions.first else { continue }
            for session in sessions.dropFirst() where order.precedes(last, session) {
                last = session
            }
            if let current = frontier, !order.precedes(last, current.session) {
                continue
            }
            frontier = (jid, last)
        }
        return frontier
    }

    /// Whether a feed row is safe to show given the frontier (rows at or before it in server order).
    public static func isWithinFrontier(
        _ session: SessionInfo,
        frontier: SessionInfo?,
        order: SessionOrdering.Order = SessionOrdering.Order()
    ) -> Bool {
        guard let frontier else { return true }
        return !order.precedes(frontier, session)
    }
}
