import Foundation
import HappyClawKit

/// Server-side paging state of one workspace's session list.
/// A workspace without a state holds its complete list (bundled response, cache, demo, old server).
public struct SessionPageState: Equatable, Sendable {
    public var total: Int
    public var hasMore: Bool
    /// Opaque server cursor for the next page (`GET /api/groups/:jid/agents?cursor=`).
    /// `nil` on servers that only support offset paging.
    public var nextCursor: String?

    public init(total: Int, hasMore: Bool, nextCursor: String? = nil) {
        self.total = total
        self.hasMore = hasMore
        self.nextCursor = nextCursor
    }
}

/// Pure paging rules for `GET /api/groups/:jid/agents?limit&cursor|offset&view=list`.
/// The server orders pinned sessions first, then by last activity; pages prefer `cursor`
/// when supplied and fall back to `offset` on older servers.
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
        return (page.sessions, SessionPageState(total: total, hasMore: true, nextCursor: page.nextCursor))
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
        return SessionPageState(total: max(page.total, sessions.count + 1), hasMore: true, nextCursor: page.nextCursor)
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

/// Shared ordering and accessibility identity for the unified cross-workspace conversation feed.
public enum UnifiedFeedOrdering {
    /// Returns `true` when `lhs` should appear before `rhs` in the cross-workspace feed.
    ///
    /// Matches the server order (`SessionOrdering`, `shared/session-order.ts`): conversations before
    /// spawn sessions, pinned conversations first and ordered by activity like the rest, instants
    /// compared after parsing. When instants tie (freshly seeded workspaces, Demo Mode), the user's
    /// Home workspace (`isHome` or `isMyHome`) sorts first, then the composite ID.
    /// Pass `order` when comparing many rows so mixed-format timestamps reuse one parser; to sort a
    /// whole feed use `sorted(_:workspace:session:id:)`, which parses every row once.
    public static func precedes(
        lhsWorkspace: WorkspaceGroup,
        lhsSession: SessionInfo,
        lhsId: String,
        rhsWorkspace: WorkspaceGroup,
        rhsSession: SessionInfo,
        rhsId: String,
        order: SessionOrdering.Order? = nil
    ) -> Bool {
        var parser = order
        return compare(
            Key(workspace: lhsWorkspace, session: lhsSession, id: lhsId, time: nil),
            Key(workspace: rhsWorkspace, session: rhsSession, id: rhsId, time: nil),
            time: { session in
                // Built at most once per call, and only when the timestamps differ in format.
                let resolved = parser ?? SessionOrdering.Order()
                parser = resolved
                return resolved.time(of: session)
            }
        )
    }

    /// Sorts feed rows in `precedes` order. Each row's instant is parsed once, with one parser.
    public static func sorted<Item>(
        _ items: [Item],
        workspace: (Item) -> WorkspaceGroup,
        session: (Item) -> SessionInfo,
        id: (Item) -> String
    ) -> [Item] {
        let order = SessionOrdering.Order()
        let keyed = items.map { item in
            (item, Key(workspace: workspace(item), session: session(item), id: id(item), time: order.time(of: session(item))))
        }
        return keyed.sorted { compare($0.1, $1.1, time: { order.time(of: $0) }) }.map(\.0)
    }

    private struct Key {
        let rank: Int
        let timestamp: String
        let isHome: Bool
        let id: String
        let session: SessionInfo
        /// Parsed instant when precomputed; `nil` parses lazily (only needed for mixed formats).
        let time: TimeInterval?

        init(workspace: WorkspaceGroup, session: SessionInfo, id: String, time: TimeInterval?) {
            rank = UnifiedFeedOrdering.rank(session)
            timestamp = UnifiedFeedOrdering.timestamp(session)
            isHome = (workspace.isHome == true) || (workspace.isMyHome == true)
            self.id = id
            self.session = session
            self.time = time
        }
    }

    private static func compare(_ lhs: Key, _ rhs: Key, time: (SessionInfo) -> TimeInterval) -> Bool {
        if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
        let lt = lhs.timestamp
        let rt = rhs.timestamp
        if lt != rt {
            // Same-shape UTC strings order like their instants; anything else is parsed.
            if lt.count == rt.count, lt.hasSuffix("Z"), rt.hasSuffix("Z") { return lt > rt }
            let lhsTime = lhs.time ?? time(lhs.session)
            let rhsTime = rhs.time ?? time(rhs.session)
            if lhsTime != rhsTime { return lhsTime > rhsTime }
        }
        if lhs.isHome != rhs.isHome { return lhs.isHome }
        return lhs.id < rhs.id
    }

    /// 0 pinned conversation, 1 conversation, 2 spawn session (the server ignores pins on spawns).
    private static func rank(_ session: SessionInfo) -> Int {
        if session.kind == "spawn" { return 2 }
        return session.isPinned ? 0 : 1
    }

    private static func timestamp(_ session: SessionInfo) -> String {
        session.kind == "spawn" ? session.createdAt : (session.lastActiveAt ?? session.createdAt)
    }

    /// Opaque unique accessibility identifier for a unified-feed session row.
    ///
    /// Format: `feed-session-<workspaceJid>::<sessionId>`.
    /// Preserves the `feed-session-` prefix queried by UI tests (`BEGINSWITH "feed-session-"`)
    /// while using `::` as the composite delimiter so hyphens inside `workspaceJid` or `sessionId`
    /// cannot collide across workspaces sharing a session id such as `"main"`. Callers must treat
    /// the suffix as opaque and never split on `-`.
    public static func accessibilityIdentifier(workspaceJid: String, sessionId: String) -> String {
        "feed-session-\(workspaceJid)::\(sessionId)"
    }
}
