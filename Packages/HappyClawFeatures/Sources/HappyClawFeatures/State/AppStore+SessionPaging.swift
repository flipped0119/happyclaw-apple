import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession

/// One workspace's fetched session window: rows plus paging state (`nil` = complete list).
struct SessionWindowFetchResult: Sendable {
    let workspaceJid: String
    let sessions: [SessionInfo]?
    let state: SessionPageState?
    let errorMessage: String?
}

/// Paging bookkeeping per workspace. Not observed: it only steers refresh and load-more requests.
struct SessionPagingBookkeeping {
    /// Rows the user paged to by scrolling or "show more"; refresh re-fetches up to this many (one request).
    /// Search and deep links load more rows without raising it, so they do not make refreshes larger.
    var browsedCount: [String: Int] = [:]
    /// Workspaces whose list was built from server pages in this run; only these keep their loaded
    /// tail on refresh (a list restored from the disk cache is replaced by the refreshed head).
    var pagedThisRun: Set<String> = []
    /// Bumped whenever a refresh applies, so a load-more that started earlier does not merge rows
    /// fetched against the old list (its offset may no longer line up).
    var refreshEpoch: [String: Int] = [:]
}

/// A workspace's in-flight next-page request. Shared across windows: a second caller awaits it
/// instead of sending the same offset again.
struct SessionPageLoad {
    let token: UUID
    let task: Task<SessionPageLoadOutcome, Never>
    /// Callers waiting on this request instead of sending their own.
    var waiters = 0
}

@MainActor
extension AppStore {
    // MARK: - Session list server paging

    func resetSessionPaging() {
        sessionPageStateByWorkspace = [:]
        sessionPaging = SessionPagingBookkeeping()
        sharedData.sessionPageLoads = [:]
    }

    /// Rows one refresh request covers for a workspace: the browsed count, one page minimum.
    func sessionRefreshTarget(in workspaceJid: String) -> Int {
        SessionListPaging.refreshLimit(loadedCount: sessionPaging.browsedCount[workspaceJid] ?? 0)
    }

    /// Fetches the first `minimumCount` rows (at least one page) of a workspace's session list.
    /// Refreshes pass `sessionRefreshTarget(in:)`, which is one request.
    /// Falls back to the full list when the server ignores `limit`.
    @inline(never)
    nonisolated static func fetchSessionWindow(
        client: HappyClawAPIClient,
        workspaceJid: String,
        minimumCount: Int = SessionListPaging.pageSize
    ) async throws -> (sessions: [SessionInfo], state: SessionPageState?) {
        var collected: [SessionInfo] = []
        var offset = 0
        var cursor: String?
        var allowCursor = true
        for _ in 0..<SessionListPaging.maxPagesPerLoad {
            let limit = SessionListPaging.refreshLimit(loadedCount: minimumCount - collected.count)
            let usedCursor = allowCursor ? cursor : nil
            let page: HappyClawAPIClient.SessionsPage
            do {
                page = try await client.fetchSessionsPage(
                    workspaceJid: workspaceJid,
                    limit: limit,
                    offset: usedCursor == nil ? offset : nil,
                    cursor: usedCursor,
                    view: "list"
                )
            } catch let error as HappyClawAPIError where usedCursor != nil && error.statusCode == 400 {
                // Server rejected a stale/invalid cursor mid-window: fall back to offset once.
                allowCursor = false
                cursor = nil
                page = try await client.fetchSessionsPage(
                    workspaceJid: workspaceJid,
                    limit: limit,
                    offset: offset,
                    cursor: nil,
                    view: "list"
                )
            }
            let prevCount = collected.count
            let window = SessionListPaging.interpret(page, limit: limit, offset: offset)
            collected = offset == 0 ? window.sessions : SessionListPaging.merge(collected, window.sessions)
            guard let state = window.state else { return (collected, nil) }
            offset += window.sessions.count
            if let usedCursor, state.nextCursor == usedCursor {
                // Guard against a misbehaving server/proxy repeating the same cursor indefinitely.
                allowCursor = false
                cursor = nil
                if collected.count == prevCount {
                    return (collected, SessionPageState(total: state.total, hasMore: true, nextCursor: nil))
                }
            } else {
                cursor = allowCursor ? state.nextCursor : nil
            }
            if collected.count >= minimumCount || window.sessions.isEmpty {
                return (collected, SessionPageState(total: state.total, hasMore: state.hasMore, nextCursor: cursor))
            }
        }
        return (collected, SessionPageState(total: max(collected.count + 1, offset), hasMore: true, nextCursor: cursor))
    }

    @inline(never)
    nonisolated static func fetchSessionWindowResult(
        client: HappyClawAPIClient,
        workspaceJid: String,
        minimumCount: Int
    ) async -> SessionWindowFetchResult {
        do {
            let window = try await fetchSessionWindow(client: client, workspaceJid: workspaceJid, minimumCount: minimumCount)
            return SessionWindowFetchResult(workspaceJid: workspaceJid, sessions: window.sessions, state: window.state, errorMessage: nil)
        } catch {
            return SessionWindowFetchResult(workspaceJid: workspaceJid, sessions: nil, state: nil, errorMessage: error.localizedDescription)
        }
    }

    /// Replaces a workspace's list with a complete list or a page-built window and records its paging state.
    func applySessionWindow(workspaceJid: String, sessions: [SessionInfo], state: SessionPageState?) {
        sessionsByWorkspace[workspaceJid] = sessions
        if let state {
            sessionPageStateByWorkspace[workspaceJid] = state
            sessionPaging.pagedThisRun.insert(workspaceJid)
        } else if sessionPageStateByWorkspace[workspaceJid] != nil {
            sessionPageStateByWorkspace.removeValue(forKey: workspaceJid)
        }
    }

    /// Applies a refreshed head window: merges it into the list as it is now (not as it was when the
    /// request started), so pages loaded meanwhile survive, and invalidates in-flight load-mores.
    func applyRefreshedSessionHead(workspaceJid: String, head: [SessionInfo], state: SessionPageState?) {
        let keepTail = sessionPaging.pagedThisRun.contains(workspaceJid)
        let merged = SessionListPaging.mergeRefreshedHead(
            current: sessionsByWorkspace[workspaceJid] ?? [],
            head: head,
            headState: state,
            keepTail: keepTail
        )
        let resolvedState: SessionPageState?
        if let state, keepTail, merged.count > head.count {
            if merged.count >= state.total {
                resolvedState = nil
            } else {
                // Keep the tail's existing cursor (not the head's) so load-more continues past the tail.
                let tailCursor = sessionPageStateByWorkspace[workspaceJid]?.nextCursor
                resolvedState = SessionPageState(total: max(state.total, merged.count + 1), hasMore: true, nextCursor: tailCursor)
            }
        } else {
            resolvedState = state
        }
        sessionPaging.refreshEpoch[workspaceJid, default: 0] += 1
        applySessionWindow(workspaceJid: workspaceJid, sessions: merged, state: resolvedState)
    }

    public func hasMoreSessions(in workspaceJid: String) -> Bool {
        sessionPageStateByWorkspace[workspaceJid]?.hasMore == true
    }

    /// Sessions the server has beyond the loaded ones (0 when the list is complete).
    public func unloadedSessionCount(in workspaceJid: String) -> Int {
        SessionListPaging.unloadedCount(
            loadedCount: sessionsByWorkspace[workspaceJid]?.count ?? 0,
            state: sessionPageStateByWorkspace[workspaceJid]
        )
    }

    /// Session count for badges: the server total when paging, else the loaded count.
    public func sessionTotal(in workspaceJid: String) -> Int {
        max(sessionsByWorkspace[workspaceJid]?.count ?? 0, sessionPageStateByWorkspace[workspaceJid]?.total ?? 0)
    }

    /// Loads the next server page of a workspace and merges it by id (no duplicates, server order).
    /// When a page of that workspace is already in flight (any window), waits for it instead of
    /// requesting the same offset again. A failure is returned and also shown in `chatError`, unless
    /// `reportsFailure` is `false` (`SessionFeedModel` shows it under the list with a retry instead).
    /// `userInitiated` (scrolling, "show more") pages by `SessionListPaging.pageSize` and raises later
    /// refreshes; search and deep links pass `false`: they want rows, so they page by `maxPageSize`.
    @discardableResult
    public func loadMoreSessions(workspaceJid: String, userInitiated: Bool = true, reportsFailure: Bool = true) async -> SessionPageLoadOutcome {
        guard apiClient != nil, hasMoreSessions(in: workspaceJid) else { return .skipped }
        let outcome: SessionPageLoadOutcome
        if let inFlight = sharedData.sessionPageLoads[workspaceJid] {
            sharedData.sessionPageLoads[workspaceJid]?.waiters += 1
            outcome = await inFlight.task.value
        } else {
            let scope = taskScope
            let token = UUID()
            let limit = userInitiated ? SessionListPaging.pageSize : SessionListPaging.maxPageSize
            // Holds this store (not weakly): the page lands in shared data for windows waiting on it.
            let task = Task<SessionPageLoadOutcome, Never> { @MainActor in
                await self.fetchNextSessionPage(workspaceJid: workspaceJid, limit: limit, scope: scope)
            }
            sharedData.sessionPageLoads[workspaceJid] = SessionPageLoad(token: token, task: task)
            outcome = await task.value
            if sharedData.sessionPageLoads[workspaceJid]?.token == token {
                sharedData.sessionPageLoads.removeValue(forKey: workspaceJid)
            }
        }
        if userInitiated { noteBrowsedSessions(in: workspaceJid) }
        if reportsFailure, case .failed(let message) = outcome { chatError = message }
        return outcome
    }

    private func noteBrowsedSessions(in workspaceJid: String) {
        let loaded = sessionsByWorkspace[workspaceJid]?.count ?? 0
        sessionPaging.browsedCount[workspaceJid] = max(sessionPaging.browsedCount[workspaceJid] ?? 0, loaded)
    }

    private func fetchNextSessionPage(workspaceJid: String, limit: Int, scope: AccountTaskScope) async -> SessionPageLoadOutcome {
        guard let client = apiClient else { return .skipped }
        // A refresh landing mid-request (any window) can reshape the list under the cursor/offset:
        // retry at most once against the refreshed list, and separately allow one 400 cursor->offset fallback.
        var allowCursor = true
        var refreshRetries = 0
        while true {
            guard scope.isActive, hasMoreSessions(in: workspaceJid) else { return .skipped }
            let epoch = sessionPaging.refreshEpoch[workspaceJid] ?? 0
            let cursor = allowCursor ? sessionPageStateByWorkspace[workspaceJid]?.nextCursor : nil
            let offset = SessionListPaging.nextOffset(loadedCount: sessionsByWorkspace[workspaceJid]?.count ?? 0)
            do {
                let page = try await client.fetchSessionsPage(
                    workspaceJid: workspaceJid,
                    limit: limit,
                    offset: cursor == nil ? offset : nil,
                    cursor: cursor,
                    view: "list"
                )
                guard scope.isActive else { return .skipped }
                if epoch != (sessionPaging.refreshEpoch[workspaceJid] ?? 0) {
                    guard refreshRetries < 1 else { return .skipped }
                    refreshRetries += 1
                    continue
                }
                let window = SessionListPaging.interpret(page, limit: limit, offset: offset)
                let current = sessionsByWorkspace[workspaceJid] ?? []
                let merged = window.state == nil && offset == 0 && cursor == nil
                    ? window.sessions
                    : SessionListPaging.merge(current, window.sessions)
                sessionPaging.pagedThisRun.insert(workspaceJid)
                applySessionWindow(workspaceJid: workspaceJid, sessions: merged, state: window.state)
                reconcileServerSessionPins(workspaceJid: workspaceJid, sessions: window.sessions)
                return .loaded
            } catch let error as HappyClawAPIError where cursor != nil && error.statusCode == 400 {
                guard scope.isActive else { return .skipped }
                if epoch != (sessionPaging.refreshEpoch[workspaceJid] ?? 0) {
                    // Refresh superseded our cursor while in flight; retry with the refreshed cursor instead of wiping it.
                    guard refreshRetries < 1 else { return .skipped }
                    refreshRetries += 1
                    continue
                }
                // Server rejected an invalid/stale cursor in the current epoch: fall back to offset once.
                allowCursor = false
                if sessionPageStateByWorkspace[workspaceJid]?.nextCursor == cursor {
                    sessionPageStateByWorkspace[workspaceJid]?.nextCursor = nil
                }
                continue
            } catch {
                return scope.isActive ? .failed("加载更多会话失败：\(error.localizedDescription)") : .skipped
            }
        }
    }

    /// Loads every remaining page (search must see all sessions) at the largest page size: up to three
    /// workspaces at a time, bounded per workspace; stops once the calling task is cancelled (search cleared).
    public func loadAllSessionPages(workspaceJids: [String]? = nil) async {
        let scope = taskScope
        let jids = (workspaceJids ?? workspaces.map(\.jid)).filter { hasMoreSessions(in: $0) }
        guard !jids.isEmpty else { return }
        let maxConcurrent = 3
        await withTaskGroup(of: Void.self) { group in
            var nextIndex = 0
            while nextIndex < min(maxConcurrent, jids.count) {
                let jid = jids[nextIndex]
                nextIndex += 1
                group.addTask { await self.loadRemainingSessionPages(workspaceJid: jid, scope: scope) }
            }
            for await _ in group {
                guard scope.isActive else {
                    group.cancelAll()
                    break
                }
                if nextIndex < jids.count {
                    let jid = jids[nextIndex]
                    nextIndex += 1
                    group.addTask { await self.loadRemainingSessionPages(workspaceJid: jid, scope: scope) }
                }
            }
        }
    }

    private func loadRemainingSessionPages(workspaceJid jid: String, scope: AccountTaskScope) async {
        var rounds = 0
        while hasMoreSessions(in: jid), rounds < SessionListPaging.maxPagesPerLoad {
            guard scope.isActive else { return }
            rounds += 1
            let before = sessionsByWorkspace[jid]?.count ?? 0
            await loadMoreSessions(workspaceJid: jid, userInitiated: false)
            if (sessionsByWorkspace[jid]?.count ?? 0) <= before && hasMoreSessions(in: jid) {
                // No progress (the page failed): stop instead of spinning.
                return
            }
        }
    }

    /// Makes sure a session outside the loaded pages is present (deep links, restored selection).
    /// Pages by `SessionListPaging.maxPageSize`: a session 2000 rows deep takes 10 requests after the first page.
    @discardableResult
    public func ensureSessionLoaded(workspaceJid: String, sessionId: String) async -> Bool {
        var rounds = 0
        while sessionsByWorkspace[workspaceJid]?.contains(where: { $0.id == sessionId }) != true {
            guard hasMoreSessions(in: workspaceJid), rounds < SessionListPaging.maxPagesPerLoad else { return false }
            rounds += 1
            let before = sessionsByWorkspace[workspaceJid]?.count ?? 0
            await loadMoreSessions(workspaceJid: workspaceJid, userInitiated: false)
            if (sessionsByWorkspace[workspaceJid]?.count ?? 0) <= before { return false }
        }
        return true
    }

    /// Feed rows that are safe to show, plus the workspace whose next page extends the feed.
    /// Rows after the earliest last-loaded row of any partially loaded workspace are held back,
    /// because unloaded sessions of that workspace could sort before them.
    func feedFrontierCut<Item>(_ items: [Item], session: (Item) -> SessionInfo, workspaceJids: [String]) -> (visible: [Item], frontierWorkspaceJid: String?, frontier: SessionInfo?) {
        let order = SessionOrdering.Order()
        guard let frontier = SessionListPaging.feedFrontier(
            loaded: sessionsByWorkspace,
            states: sessionPageStateByWorkspace,
            in: workspaceJids,
            order: order
        ) else {
            return (items, nil, nil)
        }
        let visible = items.filter {
            SessionListPaging.isWithinFrontier(session($0), frontier: frontier.session, order: order)
        }
        return (visible, frontier.workspaceJid, frontier.session)
    }
}
