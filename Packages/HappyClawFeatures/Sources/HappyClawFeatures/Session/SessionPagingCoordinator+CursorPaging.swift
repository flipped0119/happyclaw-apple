import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession

extension SessionPagingCoordinator {
    /// Fetches the first `minimumCount` rows (at least one page) of a workspace's session list
    /// using server cursors when available (`view=list`), falling back to `offset` once if the
    /// server rejects a stale cursor with HTTP 400 or repeats the same cursor.
    @inline(never)
    nonisolated static func fetchSessionWindow(
        client: HappyClawAPIClient,
        workspaceJid: String,
        minimumCount: Int = SessionListPaging.pageSize,
        canContinue: (@Sendable () async -> Bool)? = nil
    ) async throws -> (sessions: [SessionInfo], state: SessionPageState?, isAuthoritative: Bool) {
        var collected: [SessionInfo] = []
        var offset = 0
        var cursor: String?
        var allowCursor = true
        var decodingClean = true
        var maxReportedTotal = 0
        for _ in 0..<SessionListPaging.maxPagesPerLoad {
            if let canContinue, !(await canContinue()) { throw CancellationError() }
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
                if let canContinue, !(await canContinue()) { throw CancellationError() }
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
            if !page.isAuthoritativeSnapshot { decodingClean = false }
            maxReportedTotal = max(maxReportedTotal, page.total)
            let prevCount = collected.count
            let window = SessionListPaging.interpret(page, limit: limit, offset: offset)
            collected = offset == 0 ? window.sessions : SessionListPaging.merge(collected, window.sessions)
            guard let state = window.state else {
                let completeAndConsistent = decodingClean && !page.hasMore && collected.count == maxReportedTotal
                return (collected, nil, completeAndConsistent)
            }
            offset += window.sessions.count
            if let usedCursor, state.nextCursor == usedCursor {
                // Guard against a misbehaving server/proxy repeating the same cursor indefinitely.
                allowCursor = false
                cursor = nil
                if collected.count == prevCount {
                    return (collected, SessionPageState(total: state.total, hasMore: true, nextCursor: nil), decodingClean)
                }
            } else {
                cursor = allowCursor ? state.nextCursor : nil
            }
            if collected.count >= minimumCount || window.sessions.isEmpty {
                return (collected, SessionPageState(total: state.total, hasMore: state.hasMore, nextCursor: cursor), decodingClean)
            }
        }
        return (collected, SessionPageState(total: max(collected.count + 1, offset), hasMore: true, nextCursor: cursor), decodingClean)
    }

    static func fetchNextSessionPage(store: AppStore, workspaceJid: String, limit: Int, scope: AccountTaskScope) async -> SessionPageLoadOutcome {
        let enforceLock = AppLockActionGate.enforcesExternalContinuationLock
        guard let client = store.apiClient else { return .skipped }
        // A refresh or WS removal landing mid-request can reshape the list under the cursor/offset:
        // retry at most once against the refreshed list, and separately allow one 400 cursor->offset fallback.
        var allowCursor = true
        var refreshRetries = 0
        while true {
            guard AppLockActionGate.allowsContinuation(store, scope: scope, enforce: enforceLock),
                  hasMoreSessions(store: store, in: workspaceJid) else { return .skipped }
            let epoch = store.sessionPaging.refreshEpoch[workspaceJid] ?? 0
            let fetch = beginWorkspaceSessionFetch(store: store, workspaceJid: workspaceJid)
            defer { endWorkspaceSessionFetch(store: store, workspaceJid: workspaceJid, token: fetch.token) }
            let cursor = allowCursor ? store.sessionPageStateByWorkspace[workspaceJid]?.nextCursor : nil
            let offset = SessionListPaging.nextOffset(loadedCount: confirmedServerSessionCount(store: store, in: workspaceJid))
            do {
                let page = try await client.fetchSessionsPage(
                    workspaceJid: workspaceJid,
                    limit: limit,
                    offset: cursor == nil ? offset : nil,
                    cursor: cursor,
                    view: "list"
                )
                guard AppLockActionGate.allowsContinuation(store, scope: scope, enforce: enforceLock) else { return .skipped }
                if epoch != (store.sessionPaging.refreshEpoch[workspaceJid] ?? 0) {
                    guard refreshRetries < 1 else { return .skipped }
                    refreshRetries += 1
                    continue
                }
                let window = SessionListPaging.interpret(page, limit: limit, offset: offset)
                if !page.isAuthoritativeSnapshot {
                    store.sessionPaging.degradedPagingWorkspaces.insert(workspaceJid)
                }
                let current = store.sessionsByWorkspace[workspaceJid] ?? []
                let merged = window.state == nil && offset == 0 && cursor == nil && page.isAuthoritativeSnapshot && !page.hasMore
                    ? window.sessions
                    : SessionListPaging.merge(current, window.sessions)
                store.sessionPaging.pagedThisRun.insert(workspaceJid)
                let liveOnly = store.sessionPaging.liveOnlySessionIds[workspaceJid] ?? []
                let returnedIds = Set(window.sessions.map(\.id))
                let confirmedMergedCount = merged.reduce(0) { count, row in
                    count + ((liveOnly.contains(row.id) && !returnedIds.contains(row.id)) ? 0 : 1)
                }
                let isTruncatedCursorTerminal = cursor != nil && window.state == nil && confirmedMergedCount < page.total
                if isTruncatedCursorTerminal {
                    store.sessionPaging.degradedPagingWorkspaces.insert(workspaceJid)
                }
                let resolvedState: SessionPageState? = isTruncatedCursorTerminal
                    ? SessionPageState(total: page.total, hasMore: true, nextCursor: nil)
                    : window.state
                let cumulativeComplete = page.isAuthoritativeSnapshot
                    && !page.hasMore
                    && resolvedState == nil
                    && confirmedMergedCount == page.total
                    && !store.sessionPaging.degradedPagingWorkspaces.contains(workspaceJid)
                applySessionWindow(
                    store: store,
                    workspaceJid: workspaceJid,
                    sessions: merged,
                    state: resolvedState,
                    sinceAgentStatusRevision: fetch.revision,
                    serverConfirmedIds: returnedIds,
                    isAuthoritativeComplete: cumulativeComplete
                )
                let accepted = acceptedServerSessionsForPinReconciliation(
                    store: store,
                    workspaceJid: workspaceJid,
                    rawServerSessions: window.sessions,
                    sinceAgentStatusRevision: fetch.revision
                )
                store.reconcileServerSessionPins(workspaceJid: workspaceJid, sessions: accepted)
                return .loaded
            } catch let error as HappyClawAPIError where cursor != nil && error.statusCode == 400 {
                guard AppLockActionGate.allowsContinuation(store, scope: scope, enforce: enforceLock) else { return .skipped }
                if epoch != (store.sessionPaging.refreshEpoch[workspaceJid] ?? 0) {
                    guard refreshRetries < 1 else { return .skipped }
                    refreshRetries += 1
                    continue
                }
                allowCursor = false
                if store.sessionPageStateByWorkspace[workspaceJid]?.nextCursor == cursor {
                    store.sessionPageStateByWorkspace[workspaceJid]?.nextCursor = nil
                }
                continue
            } catch {
                return AppLockActionGate.allowsContinuation(store, scope: scope, enforce: enforceLock)
                    ? .failed("加载更多会话失败：\(error.localizedDescription)")
                    : .skipped
            }
        }
    }
}
