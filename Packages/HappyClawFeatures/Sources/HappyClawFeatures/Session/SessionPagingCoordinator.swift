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
    let isAuthoritative: Bool
    let agentStatusRevision: Int
    let headSequence: Int?
    let fetchToken: UUID?
    let routerSessionMutationRevision: UInt64?

    init(
        workspaceJid: String,
        sessions: [SessionInfo]?,
        state: SessionPageState?,
        errorMessage: String?,
        isAuthoritative: Bool = true,
        agentStatusRevision: Int = 0,
        headSequence: Int? = nil,
        fetchToken: UUID? = nil,
        routerSessionMutationRevision: UInt64? = nil
    ) {
        self.workspaceJid = workspaceJid
        self.sessions = sessions
        self.state = state
        self.errorMessage = errorMessage
        self.isAuthoritative = isAuthoritative
        self.agentStatusRevision = agentStatusRevision
        self.headSequence = headSequence
        self.fetchToken = fetchToken
        self.routerSessionMutationRevision = routerSessionMutationRevision
    }
}

/// Paging bookkeeping per workspace. Not observed: it only steers refresh and load-more requests.
struct SessionPagingBookkeeping {
    /// Lossless per-session compacted WS `agent_status` overlay with per-field monotonic revisions
    /// and removal identity boundaries, so arbitrary bursts (>256 events) and remove→recreate cycles
    /// during long REST refreshes replay identically to sequential WS application.
    struct CompactedAgentStatusOverlay {
        var lastRevision: Int = 0
        var removedRevision: Int = 0
        var presentRevision: Int = 0
        var status: String = "idle"
        var statusRevision: Int = 0
        var name: String?
        var nameRevision: Int = 0
        var kind: String?
        var kindRevision: Int = 0
        var sourceKindPatch: OptionalPatchValue<String> = .unchanged
        var sourceKindRevision: Int = 0
        var timestamp: String = ""

        mutating func apply(_ event: AgentStatusEvent, revision: Int, timestamp: String) {
            lastRevision = revision
            if event.isRemoved {
                removedRevision = revision
                status = "idle"
                statusRevision = 0
                name = nil
                nameRevision = 0
                kind = nil
                kindRevision = 0
                sourceKindPatch = .unchanged
                sourceKindRevision = 0
                self.timestamp = ""
                return
            }
            let recreatedAfterRemoval = removedRevision > presentRevision
            presentRevision = revision
            if self.timestamp.isEmpty || recreatedAfterRemoval {
                self.timestamp = timestamp
            }
            status = event.status
            statusRevision = revision
            if let name = event.name {
                self.name = name
                nameRevision = revision
            }
            if let kind = event.kind {
                self.kind = kind
                kindRevision = revision
            }
            if event.sourceKindPatch != .unchanged {
                sourceKindPatch = event.sourceKindPatch
                sourceKindRevision = revision
            }
        }

        func replayEvents(agentId: String, workspaceJid: String, since sinceRevision: Int) -> [AgentStatusEvent] {
            guard lastRevision > sinceRevision else { return [] }
            let removedEvent = AgentStatusEvent(
                workspaceJid: workspaceJid,
                agentId: agentId,
                status: "idle",
                resultSummary: "__removed__"
            )
            if removedRevision > sinceRevision && removedRevision >= presentRevision {
                return [removedEvent]
            }
            let presentEvent = AgentStatusEvent(
                workspaceJid: workspaceJid,
                agentId: agentId,
                status: status,
                name: nameRevision > sinceRevision ? name : nil,
                kind: kindRevision > sinceRevision ? kind : nil,
                sourceKindPatch: sourceKindRevision > sinceRevision ? sourceKindPatch : .unchanged
            )
            if removedRevision > sinceRevision && presentRevision > removedRevision {
                return [removedEvent, presentEvent]
            }
            return [presentEvent]
        }
    }

    /// Rows the user paged to by scrolling or "show more"; refresh re-fetches up to this many (one request).
    /// Search and deep links load more rows without raising it, so they do not make refreshes larger.
    var browsedCount: [String: Int] = [:]
    /// Workspaces whose list was built from server pages in this run; only these keep their loaded
    /// tail on refresh (a list restored from the disk cache is replaced by the refreshed head).
    var pagedThisRun: Set<String> = []
    /// Workspaces whose actual server response established complete, authoritative coverage
    /// (collection present, zero dropped malformed rows, `hasMore == false`, consistent `total`).
    var serverConfirmedCompleteWorkspaces: Set<String> = []
    /// Workspaces whose current paging sequence encountered at least one non-authoritative page
    /// (missing collection or dropped malformed rows), preventing a later terminal page from
    /// declaring complete coverage until a clean authoritative refresh succeeds.
    var degradedPagingWorkspaces: Set<String> = []
    /// Bumped whenever a refresh or structural WS removal applies, so a load-more that started
    /// earlier does not merge rows fetched against an outdated offset.
    var refreshEpoch: [String: Int] = [:]
    /// Session IDs introduced only via WS `agent_status` (not yet confirmed in a contiguous
    /// server-fetched window). Excluded from offset, unloaded-count, and feed-frontier math.
    var liveOnlySessionIds: [String: Set<String>] = [:]
    /// Monotonic revision per workspace bumped on each WS `agent_status` projection.
    var agentStatusRevision: [String: Int] = [:]
    /// Lossless per-session compacted WS `agent_status` overlay per workspace (`[workspaceJid: [agentId: overlay]]`),
    /// populated only while REST session fetches are in flight and pruned as soon as they finish.
    var agentStatusOverlay: [String: [String: CompactedAgentStatusOverlay]] = [:]
    /// Active per-workspace REST session fetches keyed by token → starting `agentStatusRevision`.
    var activeFetchRevisionsByWorkspace: [String: [UUID: Int]] = [:]
    /// Active bulk `/api/groups?include_sessions=1` fetches keyed by token → snapshot of starting revisions.
    var activeBulkFetchRevisions: [UUID: [String: Int]] = [:]
    /// Monotonic sequence assigned to each head-refresh request so overlapping head refreshes cannot
    /// commit out of order.
    var nextHeadRefreshSequence: Int = 0
    /// Newest committed head-refresh sequence per workspace.
    var committedHeadRefreshSequence: [String: Int] = [:]
    /// Monotonic identity epoch per session key bumped on removal so in-flight turn-trace /
    /// hydration requests from a removed session cannot repopulate a same-ID recreated session.
    var sessionIdentityEpochByKey: [String: Int] = [:]
    /// Authoritative `(deliveryStatus, deliveryMode)` saved whenever `keepingAcceptedPromotions`
    /// overlays a local `"promoting"` status onto a non-promoting server follow-up row. Absent
    /// when the server itself confirmed `"promoting"`, so failed-action cleanup never overwrites
    /// server-confirmed promotion state.
    var overlaidFollowUpAuthoritativeState: [String: (status: String, mode: String?)] = [:]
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
enum SessionPagingCoordinator {
    static func resetSessionPaging(store: AppStore) {
        store.sessionPageStateByWorkspace = [:]
        store.sessionPaging = SessionPagingBookkeeping()
        store.sharedData.sessionPageLoads = [:]
    }

    /// Rows one refresh request covers for a workspace: the browsed count, one page minimum.
    static func sessionRefreshTarget(store: AppStore, in workspaceJid: String) -> Int {
        SessionListPaging.refreshLimit(loadedCount: store.sessionPaging.browsedCount[workspaceJid] ?? 0)
    }

    /// Fetches the first `minimumCount` rows (at least one page) of a workspace's session list.
    /// Refreshes pass `sessionRefreshTarget(store:in:)`, which is one request.
    /// Falls back to the full list when the server ignores `limit`.
    @inline(never)
    nonisolated static func fetchSessionWindow(
        client: HappyClawAPIClient,
        workspaceJid: String,
        minimumCount: Int = SessionListPaging.pageSize,
        canContinue: (@Sendable () async -> Bool)? = nil
    ) async throws -> (sessions: [SessionInfo], state: SessionPageState?, isAuthoritative: Bool) {
        var collected: [SessionInfo] = []
        var offset = 0
        var decodingClean = true
        var maxReportedTotal = 0
        for _ in 0..<SessionListPaging.maxPagesPerLoad {
            if let canContinue, !(await canContinue()) { throw CancellationError() }
            let limit = SessionListPaging.refreshLimit(loadedCount: minimumCount - collected.count)
            let page = try await client.fetchSessionsPage(workspaceJid: workspaceJid, limit: limit, offset: offset)
            if !page.isAuthoritativeSnapshot { decodingClean = false }
            maxReportedTotal = max(maxReportedTotal, page.total)
            let window = SessionListPaging.interpret(page, limit: limit, offset: offset)
            if offset == 0 {
                collected = window.sessions
            } else {
                collected = SessionListPaging.merge(collected, window.sessions)
            }
            // Explicit `hasMore == true` or cumulative collected count falling short of reported
            // `total` (e.g. overlapping/duplicate pages omitting a row) must never authorize
            // destructive SQLite replacement.
            guard let state = window.state else {
                let completeAndConsistent = decodingClean && !page.hasMore && collected.count == maxReportedTotal
                return (collected, nil, completeAndConsistent)
            }
            offset += window.sessions.count
            if collected.count >= minimumCount || window.sessions.isEmpty {
                return (collected, state, decodingClean)
            }
        }
        return (collected, SessionPageState(total: max(collected.count + 1, offset), hasMore: true), decodingClean)
    }

    @inline(never)
    nonisolated static func fetchSessionWindowResult(
        client: HappyClawAPIClient,
        workspaceJid: String,
        minimumCount: Int,
        agentStatusRevision: Int = 0,
        headSequence: Int? = nil,
        fetchToken: UUID? = nil,
        routerSessionMutationRevision: UInt64? = nil,
        canContinue: (@Sendable () async -> Bool)? = nil
    ) async -> SessionWindowFetchResult {
        do {
            let window = try await fetchSessionWindow(client: client, workspaceJid: workspaceJid, minimumCount: minimumCount, canContinue: canContinue)
            return SessionWindowFetchResult(workspaceJid: workspaceJid, sessions: window.sessions, state: window.state, errorMessage: nil, isAuthoritative: window.isAuthoritative, agentStatusRevision: agentStatusRevision, headSequence: headSequence, fetchToken: fetchToken, routerSessionMutationRevision: routerSessionMutationRevision)
        } catch {
            return SessionWindowFetchResult(workspaceJid: workspaceJid, sessions: nil, state: nil, errorMessage: error.localizedDescription, isAuthoritative: false, agentStatusRevision: agentStatusRevision, headSequence: headSequence, fetchToken: fetchToken, routerSessionMutationRevision: routerSessionMutationRevision)
        }
    }

    /// Returns only server-returned sessions that survived post-fetch WS overlay reconciliation
    /// AND were not removed/recreated since `sinceAgentStatusRevision`, so pin reconciliation never
    /// revives deleted or pre-recreation identities in local or iCloud pin preferences.
    static func acceptedServerSessionsForPinReconciliation(
        store: AppStore,
        workspaceJid: String,
        rawServerSessions: [SessionInfo],
        sinceAgentStatusRevision: Int? = nil
    ) -> [SessionInfo] {
        let survivingIds = Set((store.sessionsByWorkspace[workspaceJid] ?? []).map(\.id))
        let overlay = store.sessionPaging.agentStatusOverlay[workspaceJid] ?? [:]
        return rawServerSessions.filter { session in
            guard survivingIds.contains(session.id) else { return false }
            if let sinceRev = sinceAgentStatusRevision,
               let entry = overlay[session.id],
               entry.removedRevision > sinceRev {
                return false
            }
            return true
        }
    }

    static func confirmedServerSessionCount(store: AppStore, in workspaceJid: String) -> Int {
        let sessions = store.sessionsByWorkspace[workspaceJid] ?? []
        let liveOnly = store.sessionPaging.liveOnlySessionIds[workspaceJid] ?? []
        guard !liveOnly.isEmpty else { return sessions.count }
        return sessions.reduce(0) { $0 + (liveOnly.contains($1.id) ? 0 : 1) }
    }

    static func hasConfirmedCompleteSessionList(store: AppStore, in workspaceJid: String) -> Bool {
        store.sessionPaging.serverConfirmedCompleteWorkspaces.contains(workspaceJid) && !hasMoreSessions(store: store, in: workspaceJid)
    }

    static func beginWorkspaceSessionFetch(store: AppStore, workspaceJid: String) -> (token: UUID, revision: Int, headSequence: Int) {
        let token = UUID()
        let revision = store.sessionPaging.agentStatusRevision[workspaceJid] ?? 0
        store.sessionPaging.activeFetchRevisionsByWorkspace[workspaceJid, default: [:]][token] = revision
        store.sessionPaging.nextHeadRefreshSequence += 1
        return (token, revision, store.sessionPaging.nextHeadRefreshSequence)
    }

    static func endWorkspaceSessionFetch(store: AppStore, workspaceJid: String, token: UUID) {
        store.sessionPaging.activeFetchRevisionsByWorkspace[workspaceJid]?.removeValue(forKey: token)
        if store.sessionPaging.activeFetchRevisionsByWorkspace[workspaceJid]?.isEmpty == true {
            store.sessionPaging.activeFetchRevisionsByWorkspace.removeValue(forKey: workspaceJid)
        }
        pruneOverlay(store: store, for: workspaceJid)
    }

    static func beginBulkSessionFetch(store: AppStore) -> (token: UUID, revisions: [String: Int], headSequence: Int) {
        let token = UUID()
        let revisions = store.sessionPaging.agentStatusRevision
        store.sessionPaging.activeBulkFetchRevisions[token] = revisions
        store.sessionPaging.nextHeadRefreshSequence += 1
        return (token, revisions, store.sessionPaging.nextHeadRefreshSequence)
    }

    static func endBulkSessionFetch(store: AppStore, token: UUID) {
        store.sessionPaging.activeBulkFetchRevisions.removeValue(forKey: token)
        for jid in Array(store.sessionPaging.agentStatusOverlay.keys) {
            pruneOverlay(store: store, for: jid)
        }
    }

    private static func minimumOutstandingFetchRevision(store: AppStore, for workspaceJid: String) -> Int? {
        var minRev: Int?
        if let perWorkspace = store.sessionPaging.activeFetchRevisionsByWorkspace[workspaceJid] {
            for rev in perWorkspace.values {
                minRev = minRev.map { min($0, rev) } ?? rev
            }
        }
        for bulk in store.sessionPaging.activeBulkFetchRevisions.values {
            let rev = bulk[workspaceJid] ?? 0
            minRev = minRev.map { min($0, rev) } ?? rev
        }
        return minRev
    }

    private static func pruneOverlay(store: AppStore, for workspaceJid: String) {
        guard let minRev = minimumOutstandingFetchRevision(store: store, for: workspaceJid) else {
            store.sessionPaging.agentStatusOverlay.removeValue(forKey: workspaceJid)
            return
        }
        guard var workspaceOverlay = store.sessionPaging.agentStatusOverlay[workspaceJid] else { return }
        workspaceOverlay = workspaceOverlay.filter { $0.value.lastRevision > minRev }
        store.sessionPaging.agentStatusOverlay[workspaceJid] = workspaceOverlay.isEmpty ? nil : workspaceOverlay
    }

    /// Projects a WS `agent_status` event into `store.sessionsByWorkspace`, tracking live-only rows
    /// separately from server-confirmed pagination coverage, invalidating cached/coalesced group
    /// GET responses, and recording a lossless per-session overlay while REST fetches are active.
    static func applyAgentStatus(store: AppStore, event: AgentStatusEvent) {
        let jid = event.workspaceJid
        let previous = store.sessionsByWorkspace[jid] ?? []
        let timestamp = HCISO8601.plain.string(from: store.now())
        let nextRevision = (store.sessionPaging.agentStatusRevision[jid] ?? 0) + 1
        store.sessionPaging.agentStatusRevision[jid] = nextRevision
        if minimumOutstandingFetchRevision(store: store, for: jid) != nil {
            var workspaceOverlay = store.sessionPaging.agentStatusOverlay[jid] ?? [:]
            var entry = workspaceOverlay[event.agentId] ?? .init()
            entry.apply(event, revision: nextRevision, timestamp: timestamp)
            workspaceOverlay[event.agentId] = entry
            store.sessionPaging.agentStatusOverlay[jid] = workspaceOverlay
        }

        // Invalidate cached / coalesced /api/groups & /agents responses so a refresh starting
        // after this WS event never receives a stale cached or pre-WS coalesced GET.
        store.apiClient?.invalidateResponseCacheSoon(forMutationPath: "/api/groups")

        let existedBefore = previous.contains { $0.id == event.agentId }
        if event.isRemoved {
            let wasLiveOnly = store.sessionPaging.liveOnlySessionIds[jid]?.remove(event.agentId) != nil
            if store.sessionPaging.liveOnlySessionIds[jid]?.isEmpty == true {
                store.sessionPaging.liveOnlySessionIds.removeValue(forKey: jid)
            }
            if existedBefore && !wasLiveOnly {
                store.sessionPaging.refreshEpoch[jid, default: 0] += 1
            }
            // Invalidate any in-flight optimistic pin mutation and tombstone persisted pin state
            // so a pre-removal pin completion/rollback cannot mutate a same-ID recreated session.
            let pinKey = "\(jid)#agent:\(event.agentId)"
            if let existingPin = store.pinnedSessionsByKey[pinKey] {
                let tombstoneTs = max(store.now().timeIntervalSince1970, existingPin.updatedAt + 0.001)
                store.pinnedSessionsByKey[pinKey] = SyncedSessionPin(pinned: false, pinnedAt: nil, updatedAt: tombstoneTs)
                store.saveLocalPinnedSessions()
            }
            // Evict all conversation-scoped runtime/cache state for the removed session so a
            // same-ID recreation never displays stale messages, follow-ups, streaming state, or traces.
            let deletedKey = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: event.agentId)
            store.sessionPaging.sessionIdentityEpochByKey[deletedKey, default: 0] += 1
            store.sessionContentLoadsInFlight.remove(deletedKey)
            store.loadingMessageKeys.remove(deletedKey)
            store.modelSelectionRequestGenBySessionKey[deletedKey, default: 0] += 1
            store.sharedData.modelSelectionRollbackBySessionKey.removeValue(forKey: deletedKey)
            store.modelSelectionBySessionKey.removeValue(forKey: deletedKey)
            store.modelSummaryBySessionKey.removeValue(forKey: deletedKey)
            store.apiClient?.invalidateResponseCacheSoon(forMutationPath: "/follow-ups")
            store.markAuthoritativeMessageReconcile(for: deletedKey)
            store.sharedData.threadLedger.clearSession(deletedKey, at: store.now())
            store.messagesBySessionKey.removeValue(forKey: deletedKey)
            store.cachePlaceholderIdsBySessionKey.removeValue(forKey: deletedKey)
            store.followUpsBySessionKey.removeValue(forKey: deletedKey)
            store.reducerBySessionKey.removeValue(forKey: deletedKey)
            store.activeRunIdBySessionKey.removeValue(forKey: deletedKey)
            store.runnerStates.removeValue(forKey: deletedKey)
            store.contextUsageBySessionKey.removeValue(forKey: deletedKey)
            let tracePrefix = "\(store.identityNamespace)::\(deletedKey)::"
            for (traceKey, entry) in store.turnTraceInFlightTasks where traceKey.hasPrefix(tracePrefix) {
                entry.task.cancel()
                store.turnTraceInFlightTasks.removeValue(forKey: traceKey)
            }
            store.turnTracesByKey = store.turnTracesByKey.filter { !$0.key.hasPrefix(tracePrefix) }
            store.turnTraceLoadingKeys = store.turnTraceLoadingKeys.filter { !$0.hasPrefix(tracePrefix) }
            store.turnTraceFailedKeys = store.turnTraceFailedKeys.filter { !$0.hasPrefix(tracePrefix) }
            store.serverConfirmedSessions.insert(deletedKey)
            store.evictCachedMessages(for: deletedKey)
            if store.appEnvironment == nil, store.selectedWorkspaceJid == jid, store.selectedSessionId == event.agentId {
                store.selectedSessionId = nil
            }
            if let env = store.appEnvironment {
                let scope = store.taskScope
                let removedRevision = nextRevision
                scope.spawn { [weak env, weak store] in
                    guard let env, let store, scope.isActive else { return }
                    // Guard against same-ID recreation arriving before async scene cleanup executes.
                    let recreated = store.sessionsByWorkspace[jid]?.contains(where: { $0.id == event.agentId }) == true
                    if recreated && (store.sessionPaging.agentStatusRevision[jid] ?? 0) > removedRevision {
                        return
                    }
                    await env.handleDeletedSession(workspaceJid: jid, sessionId: event.agentId)
                }
            }
        } else if !existedBefore {
            store.sessionPaging.liveOnlySessionIds[jid, default: []].insert(event.agentId)
        }

        let updated = HCAgentStatusSessionMergePolicy.applyAgentStatus(
            event,
            to: previous,
            fallbackTimestamp: timestamp
        )
        let sorted = SessionOrdering.sort(updated)
        if store.sessionsByWorkspace[jid] != sorted {
            store.sessionsByWorkspace[jid] = sorted
            if event.isRemoved || !existedBefore {
                store.saveStateCacheIfChanged("sessions_by_workspace", value: store.sessionsByWorkspace)
            }
        }
    }

    /// Replaces a workspace's list with a complete list or a page-built window and records its paging state.
    /// When `sinceAgentStatusRevision` is supplied, replays any WS `agent_status` mutations that landed
    /// after the REST request started so stale snapshots cannot undo newer removals/status/sourceKind updates.
    static func applySessionWindow(
        store: AppStore,
        workspaceJid: String,
        sessions: [SessionInfo],
        state: SessionPageState?,
        sinceAgentStatusRevision: Int? = nil,
        serverConfirmedIds: Set<String>? = nil,
        isAuthoritativeComplete: Bool? = nil
    ) {
        let previous = store.sessionsByWorkspace[workspaceJid] ?? []
        var merged = HCAgentStatusSessionMergePolicy.mergeLoadedSessions(
            sessions,
            preservingFrom: previous
        )
        let authoritativeComplete = isAuthoritativeComplete ?? (state == nil)
        if authoritativeComplete {
            store.sessionPaging.serverConfirmedCompleteWorkspaces.insert(workspaceJid)
        } else {
            store.sessionPaging.serverConfirmedCompleteWorkspaces.remove(workspaceJid)
        }
        let confirmedIds = serverConfirmedIds ?? Set(sessions.map(\.id))
        if var liveOnly = store.sessionPaging.liveOnlySessionIds[workspaceJid] {
            // Only IDs actually confirmed by REST (or discarded from `merged`) leave `liveOnlySessionIds`;
            // unconfirmed WS-only rows retained across terminal or degraded pages stay live-only.
            liveOnly.subtract(confirmedIds)
            liveOnly.formIntersection(Set(merged.map(\.id)))
            store.sessionPaging.liveOnlySessionIds[workspaceJid] = liveOnly.isEmpty ? nil : liveOnly
        }

        if let sinceRevision = sinceAgentStatusRevision,
           let overlay = store.sessionPaging.agentStatusOverlay[workspaceJid] {
            let pending = overlay
                .filter { $0.value.lastRevision > sinceRevision }
                .sorted { $0.value.lastRevision < $1.value.lastRevision }
            if !pending.isEmpty {
                for (agentId, entry) in pending {
                    let events = entry.replayEvents(agentId: agentId, workspaceJid: workspaceJid, since: sinceRevision)
                    for replay in events {
                        let existed = merged.contains { $0.id == agentId }
                        merged = HCAgentStatusSessionMergePolicy.applyAgentStatus(
                            replay,
                            to: merged,
                            fallbackTimestamp: entry.timestamp
                        )
                        if replay.isRemoved {
                            store.sessionPaging.liveOnlySessionIds[workspaceJid]?.remove(agentId)
                            if store.sessionPaging.liveOnlySessionIds[workspaceJid]?.isEmpty == true {
                                store.sessionPaging.liveOnlySessionIds.removeValue(forKey: workspaceJid)
                            }
                        } else if !existed && (!confirmedIds.contains(agentId) || entry.removedRevision > sinceRevision) {
                            store.sessionPaging.liveOnlySessionIds[workspaceJid, default: []].insert(agentId)
                        }
                    }
                }
                merged = SessionOrdering.sort(merged)
            }
        }

        store.sessionsByWorkspace[workspaceJid] = merged
        if let state {
            store.sessionPageStateByWorkspace[workspaceJid] = state
            store.sessionPaging.pagedThisRun.insert(workspaceJid)
        } else if store.sessionPageStateByWorkspace[workspaceJid] != nil {
            store.sessionPageStateByWorkspace.removeValue(forKey: workspaceJid)
        }
    }

    /// Applies a refreshed head window: merges it into the list as it is now (not as it was when the
    /// request started), so pages loaded meanwhile survive, and invalidates in-flight load-mores.
    /// Rejects stale overlapping head refreshes whose `headSequence` predates a newer committed head.
    @discardableResult
    static func applyRefreshedSessionHead(
        store: AppStore,
        workspaceJid: String,
        head: [SessionInfo],
        state: SessionPageState?,
        sinceAgentStatusRevision: Int? = nil,
        headSequence: Int? = nil,
        isAuthoritative: Bool = true
    ) -> Bool {
        if let headSequence,
           headSequence <= (store.sessionPaging.committedHeadRefreshSequence[workspaceJid] ?? 0) {
            return false
        }
        if let headSequence {
            store.sessionPaging.committedHeadRefreshSequence[workspaceJid] = headSequence
        }
        let keepTail = store.sessionPaging.pagedThisRun.contains(workspaceJid)
        let current = store.sessionsByWorkspace[workspaceJid] ?? []
        let liveOnly = store.sessionPaging.liveOnlySessionIds[workspaceJid] ?? []
        let confirmedCurrent = liveOnly.isEmpty ? current : current.filter { !liveOnly.contains($0.id) }
        if isAuthoritative {
            store.sessionPaging.degradedPagingWorkspaces.remove(workspaceJid)
        } else {
            store.sessionPaging.degradedPagingWorkspaces.insert(workspaceJid)
        }
        // When decoding was non-authoritative (missing collection or dropped malformed rows), merge
        // newly decoded rows into existing confirmed rows instead of replacing/clearing them, so
        // active window selections and composer state are never wiped by malformed payloads.
        let merged: [SessionInfo] = if !isAuthoritative {
            SessionListPaging.merge(confirmedCurrent, head)
        } else {
            SessionListPaging.mergeRefreshedHead(
                current: confirmedCurrent,
                head: head,
                headState: state,
                keepTail: keepTail
            )
        }
        let resolvedState: SessionPageState?
        if let state, keepTail, merged.count > head.count {
            if merged.count >= state.total {
                resolvedState = nil
            } else {
                resolvedState = SessionPageState(total: max(state.total, merged.count + 1), hasMore: true)
            }
        } else {
            resolvedState = state
        }
        // Only the actual server head response (never a partial head merged with unverified tail rows)
        // can authorize destructive SQLite replacement or sole-session monitor fallback.
        let serverResponseAuthoritativeComplete = isAuthoritative && state == nil
        let restConfirmedIds = Set(head.map(\.id))
        let mergedServerIds = Set(merged.map(\.id))
        let preservedLiveOnly = serverResponseAuthoritativeComplete ? [] : current.filter { liveOnly.contains($0.id) && !mergedServerIds.contains($0.id) }
        let combined = preservedLiveOnly.isEmpty ? merged : SessionOrdering.sort(merged + preservedLiveOnly)
        store.sessionPaging.refreshEpoch[workspaceJid, default: 0] += 1
        applySessionWindow(
            store: store,
            workspaceJid: workspaceJid,
            sessions: combined,
            state: resolvedState,
            sinceAgentStatusRevision: sinceAgentStatusRevision,
            serverConfirmedIds: isAuthoritative ? mergedServerIds : restConfirmedIds,
            isAuthoritativeComplete: serverResponseAuthoritativeComplete
        )
        return true
    }

    static func hasMoreSessions(store: AppStore, in workspaceJid: String) -> Bool {
        store.sessionPageStateByWorkspace[workspaceJid]?.hasMore == true
    }

    /// Sessions the server has beyond the loaded ones (0 when the list is complete).
    static func unloadedSessionCount(store: AppStore, in workspaceJid: String) -> Int {
        SessionListPaging.unloadedCount(
            loadedCount: confirmedServerSessionCount(store: store, in: workspaceJid),
            state: store.sessionPageStateByWorkspace[workspaceJid]
        )
    }

    /// Session count for badges: the server total when paging, else the loaded count.
    static func sessionTotal(store: AppStore, in workspaceJid: String) -> Int {
        max(store.sessionsByWorkspace[workspaceJid]?.count ?? 0, store.sessionPageStateByWorkspace[workspaceJid]?.total ?? 0)
    }

    /// Loads the next server page of a workspace and merges it by id (no duplicates, server order).
    /// When a page of that workspace is already in flight (any window), waits for it instead of
    /// requesting the same offset again. A failure is returned and also shown in `chatError`, unless
    /// `reportsFailure` is `false` (`SessionFeedModel` shows it under the list with a retry instead).
    /// `userInitiated` (scrolling, "show more") pages by `SessionListPaging.pageSize` and raises later
    /// refreshes; search and deep links pass `false`: they want rows, so they page by `maxPageSize`.
    @discardableResult
    static func loadMoreSessions(store: AppStore, workspaceJid: String, userInitiated: Bool = true, reportsFailure: Bool = true) async -> SessionPageLoadOutcome {
        let canContinue = AppLockActionGate.continuationCheck(for: store)
        guard canContinue(), store.apiClient != nil, hasMoreSessions(store: store, in: workspaceJid) else { return .skipped }
        let outcome: SessionPageLoadOutcome
        if let inFlight = store.sharedData.sessionPageLoads[workspaceJid] {
            store.sharedData.sessionPageLoads[workspaceJid]?.waiters += 1
            outcome = await inFlight.task.value
        } else {
            let scope = store.taskScope
            let token = UUID()
            let limit = userInitiated ? SessionListPaging.pageSize : SessionListPaging.maxPageSize
            let task = Task<SessionPageLoadOutcome, Never> { @MainActor [weak store] in
                guard let store, canContinue() else { return .skipped }
                return await fetchNextSessionPage(store: store, workspaceJid: workspaceJid, limit: limit, scope: scope)
            }
            store.sharedData.sessionPageLoads[workspaceJid] = SessionPageLoad(token: token, task: task)
            outcome = await task.value
            if store.sharedData.sessionPageLoads[workspaceJid]?.token == token {
                store.sharedData.sessionPageLoads.removeValue(forKey: workspaceJid)
            }
        }
        guard canContinue() else { return .skipped }
        if userInitiated { noteBrowsedSessions(store: store, in: workspaceJid) }
        if reportsFailure, case .failed(let message) = outcome { store.chatError = message }
        return outcome
    }

    private static func noteBrowsedSessions(store: AppStore, in workspaceJid: String) {
        let loaded = store.sessionsByWorkspace[workspaceJid]?.count ?? 0
        store.sessionPaging.browsedCount[workspaceJid] = max(store.sessionPaging.browsedCount[workspaceJid] ?? 0, loaded)
    }

    private static func fetchNextSessionPage(store: AppStore, workspaceJid: String, limit: Int, scope: AccountTaskScope) async -> SessionPageLoadOutcome {
        let enforceLock = AppLockActionGate.enforcesExternalContinuationLock
        guard let client = store.apiClient else { return .skipped }
        // A refresh or WS removal landing mid-request can reshape the list under the offset: drop
        // the page and request it again against the updated list (once).
        for _ in 0..<2 {
            guard AppLockActionGate.allowsContinuation(store, scope: scope, enforce: enforceLock), hasMoreSessions(store: store, in: workspaceJid) else { return .skipped }
            let epoch = store.sessionPaging.refreshEpoch[workspaceJid] ?? 0
            let fetch = beginWorkspaceSessionFetch(store: store, workspaceJid: workspaceJid)
            defer { endWorkspaceSessionFetch(store: store, workspaceJid: workspaceJid, token: fetch.token) }
            let offset = SessionListPaging.nextOffset(loadedCount: confirmedServerSessionCount(store: store, in: workspaceJid))
            do {
                let page = try await client.fetchSessionsPage(workspaceJid: workspaceJid, limit: limit, offset: offset)
                guard AppLockActionGate.allowsContinuation(store, scope: scope, enforce: enforceLock) else { return .skipped }
                guard epoch == (store.sessionPaging.refreshEpoch[workspaceJid] ?? 0) else { continue }
                let window = SessionListPaging.interpret(page, limit: limit, offset: offset)
                if !page.isAuthoritativeSnapshot {
                    store.sessionPaging.degradedPagingWorkspaces.insert(workspaceJid)
                }
                let current = store.sessionsByWorkspace[workspaceJid] ?? []
                let merged = window.state == nil && offset == 0 && page.isAuthoritativeSnapshot && !page.hasMore
                    ? window.sessions
                    : SessionListPaging.merge(current, window.sessions)
                store.sessionPaging.pagedThisRun.insert(workspaceJid)
                let cumulativeComplete = page.isAuthoritativeSnapshot
                    && !page.hasMore
                    && window.state == nil
                    && !store.sessionPaging.degradedPagingWorkspaces.contains(workspaceJid)
                applySessionWindow(
                    store: store,
                    workspaceJid: workspaceJid,
                    sessions: merged,
                    state: window.state,
                    sinceAgentStatusRevision: fetch.revision,
                    serverConfirmedIds: Set(window.sessions.map(\.id)),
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
            } catch {
                return AppLockActionGate.allowsContinuation(store, scope: scope, enforce: enforceLock) ? .failed("加载更多会话失败：\(error.localizedDescription)") : .skipped
            }
        }
        return .skipped
    }

    /// Loads every remaining page (search must see all sessions) at the largest page size: up to three
    /// workspaces at a time, bounded per workspace; stops once the calling task is cancelled (search cleared).
    static func loadAllSessionPages(store: AppStore, workspaceJids: [String]? = nil) async {
        let scope = store.taskScope
        let jids = (workspaceJids ?? store.workspaces.map(\.jid)).filter { hasMoreSessions(store: store, in: $0) }
        guard !jids.isEmpty else { return }
        let maxConcurrent = 3
        await withTaskGroup(of: Void.self) { group in
            var nextIndex = 0
            while nextIndex < min(maxConcurrent, jids.count) {
                let jid = jids[nextIndex]
                nextIndex += 1
                group.addTask {
                    await loadRemainingSessionPages(store: store, workspaceJid: jid, scope: scope)
                }
            }
            for await _ in group {
                guard scope.isActive else {
                    group.cancelAll()
                    break
                }
                if nextIndex < jids.count {
                    let jid = jids[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        await loadRemainingSessionPages(store: store, workspaceJid: jid, scope: scope)
                    }
                }
            }
        }
    }

    private static func loadRemainingSessionPages(store: AppStore, workspaceJid jid: String, scope: AccountTaskScope) async {
        var rounds = 0
        while hasMoreSessions(store: store, in: jid), rounds < SessionListPaging.maxPagesPerLoad {
            guard scope.isActive else { return }
            rounds += 1
            let before = confirmedServerSessionCount(store: store, in: jid)
            await loadMoreSessions(store: store, workspaceJid: jid, userInitiated: false)
            if confirmedServerSessionCount(store: store, in: jid) <= before && hasMoreSessions(store: store, in: jid) {
                // No progress (the page failed): stop instead of spinning.
                return
            }
        }
    }

    /// Makes sure a session outside the loaded pages is present (deep links, restored selection).
    /// Pages by `SessionListPaging.maxPageSize`: a session 2000 rows deep takes 10 requests after the first page.
    @discardableResult
    static func ensureSessionLoaded(store: AppStore, workspaceJid: String, sessionId: String) async -> Bool {
        let canContinue = AppLockActionGate.continuationCheck(for: store)
        var rounds = 0
        while store.sessionsByWorkspace[workspaceJid]?.contains(where: { $0.id == sessionId }) != true {
            guard canContinue(), hasMoreSessions(store: store, in: workspaceJid), rounds < SessionListPaging.maxPagesPerLoad else { return false }
            rounds += 1
            let before = confirmedServerSessionCount(store: store, in: workspaceJid)
            await loadMoreSessions(store: store, workspaceJid: workspaceJid, userInitiated: false)
            if !canContinue() || confirmedServerSessionCount(store: store, in: workspaceJid) <= before { return false }
        }
        return true
    }

    /// Feed rows that are safe to show, plus the workspace whose next page extends the feed.
    /// Rows after the earliest last-loaded row of any partially loaded workspace are held back,
    /// because unloaded sessions of that workspace could sort before them.
    static func feedFrontierCut<Item>(store: AppStore, _ items: [Item], session: (Item) -> SessionInfo, workspaceJids: [String]) -> (visible: [Item], frontierWorkspaceJid: String?, frontier: SessionInfo?) {
        let order = SessionOrdering.Order()
        let confirmedLoaded: [String: [SessionInfo]] = Dictionary(
            workspaceJids.compactMap { jid in
                guard let sessions = store.sessionsByWorkspace[jid] else { return nil }
                let liveOnly = store.sessionPaging.liveOnlySessionIds[jid] ?? []
                let confirmed = liveOnly.isEmpty ? sessions : sessions.filter { !liveOnly.contains($0.id) }
                return (jid, confirmed)
            },
            uniquingKeysWith: { _, latest in latest }
        )
        guard let frontier = SessionListPaging.feedFrontier(
            loaded: confirmedLoaded,
            states: store.sessionPageStateByWorkspace,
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
