import Foundation
import HappyClawCore
import HappyClawKit

/// Read live transitions once per directory update, including signals for sessions outside
/// the loaded page. An archived workspace can still require an answer.
struct WorkspaceSidebarProjection {
    let attention: HCWorkspaceAttentionResult
    let groups: [HCWorkspaceAgentGroup]
    let archived: [WorkspaceGroup]
    let sortedWorkspaces: [WorkspaceGroup]
    let showsFilter: Bool
    let isFiltering: Bool
    let agentNames: [String: String]
    let avatarJids: Set<String>
    let activeSessionsOnly: Bool
    let localSessionInteractionMs: [String: Int64]
    private let localWorkspaceInteractionMs: [String: Int64]
    private let sessionsSnapshot: [String: [SessionInfo]]
    private let activeKeys: Set<String>
    private let runningKeys: Set<String>
    private let humanRunningWorkspaces: Set<String>
    private let humanAttentionWorkspaces: Set<String>
    private let activityByWorkspace: [String: HCWorkspaceHumanActivityPolicy.WorkspaceActivity]
    private let unloadedActiveCountByWorkspace: [String: Int]
    let candidates: [String: HCWorkspaceAttentionCandidate]

    @MainActor
    init(store: AppStore, account: AccountSession?, mode: HCWorkspaceSidebarFilterMode, query: String, manualOpen: Bool) {
        avatarJids = HCWorkspaceIconResolver.avatarJids(in: store.workspaces)
        activeSessionsOnly = mode == .active
        let prefs = account?.workspaceSidebarPrefs
        let archivedJids = prefs?.archivedJids ?? []
        let profiles = account?.agentDirectory.profiles ?? []
        let names = Dictionary(profiles.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        agentNames = names
        let humanMaps = HCSessionSwitchHistoryStore.shared.humanInteractionMaps(for: store, account: account)
        localWorkspaceInteractionMs = humanMaps.workspaces
        localSessionInteractionMs = humanMaps.sessions
        let savedCustomOrder = HCSessionSwitchHistoryStore.savedCustomWorkspaceOrder(for: store, account: account)
        let shared = store.sharedData
        var needsPerson = shared.waitingQuestionSessionKeys.union(shared.workItemsStore.waitingAnswerKeys)
        needsPerson.formUnion(shared.usageLimitWaits.keys)
        for item in shared.workItemsStore.needsMeItems where WorkItemPolicy.needsPerson(item) {
            guard let jid = item.workspaceJid else { continue }
            let key = item.agentId.map { SessionAddress.runtimeJid(workspaceJid: jid, sessionId: $0) }
            needsPerson.insert(key ?? jid)
        }
        var failureKeys = Set<String>()
        for (key, failed) in shared.systemRunFailures where failed { failureKeys.insert(key) }
        var waiting = needsPerson.union(failureKeys)
        var running = shared.streamingSessionKeys
        for (key, state) in shared.runnerStates where state == "running" { running.insert(key) }
        running.subtract(shared.interruptedSessionKeys)
        running.formUnion(shared.stoppingSessionKeys)
        let sessions = store.sessionsByWorkspace
        sessionsSnapshot = sessions
        var loadedSessionsByKey: [String: SessionInfo] = [:]
        for (jid, rows) in sessions {
            for row in rows {
                let key = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: row.id)
                loadedSessionsByKey[key] = row
                if row.status == "error" {
                    failureKeys.insert(key)
                    waiting.insert(key)
                } else if row.isRunning && !shared.hasSyncedActiveRunSnapshot {
                    if !shared.interruptedSessionKeys.contains(key), shared.runnerStates[key] != "idle" {
                        running.insert(key)
                    }
                }
            }
        }
        let allActiveKeys = running.union(waiting).union(shared.systemUnreadCompletedAt.keys)
        var matchedSessions = Set<String>()
        if !query.isEmpty {
            for (jid, rows) in sessions {
                for row in rows {
                    let key = SessionAddress.runtimeJid(workspaceJid: jid, sessionId: row.id)
                    if mode == .active && !allActiveKeys.contains(key) { continue }
                    if row.name.localizedCaseInsensitiveContains(query)
                        || row.lastMessagePreview?.localizedCaseInsensitiveContains(query) == true {
                        matchedSessions.insert(jid)
                    }
                }
            }
        }

        func byWorkspace(_ keys: Set<String>) -> [String: [String]] {
            Dictionary(grouping: keys.sorted()) { SessionAddress.split($0).workspaceJid }
        }
        let waits = byWorkspace(waiting)
        let unread = byWorkspace(Set(shared.systemUnreadCompletedAt.keys))
        activeKeys = allActiveKeys
        runningKeys = running

        func isKnownAutomated(_ key: String) -> Bool {
            guard let session = loadedSessionsByKey[key] else { return false }
            return HCWorkspaceHumanActivityPolicy.isAutomatedOrPipeline(session)
        }
        var humanRunning = Set<String>()
        for key in running where !isKnownAutomated(key) {
            humanRunning.insert(SessionAddress.split(key).workspaceJid)
        }
        // Only genuine waiting/approval requests (including automated pipelines needing human action)
        // plus non-automated human failures/unread claim TopN keep-alive slots (FLP-516).
        var humanAttention = Set(needsPerson.map { SessionAddress.split($0).workspaceJid })
        for key in failureKeys where !isKnownAutomated(key) {
            humanAttention.insert(SessionAddress.split(key).workspaceJid)
        }
        for key in shared.systemUnreadCompletedAt.keys where !isKnownAutomated(key) {
            humanAttention.insert(SessionAddress.split(key).workspaceJid)
        }
        humanRunningWorkspaces = humanRunning
        humanAttentionWorkspaces = humanAttention

        var unloadedActive: [String: Set<String>] = [:]
        let loadedIdsByWorkspace = Dictionary(
            sessions.map { ($0.key, Set($0.value.map(\.id))) },
            uniquingKeysWith: { _, latest in latest }
        )
        for key in activeKeys {
            let (wsJid, sid) = SessionAddress.split(key)
            if let sid, !sid.isEmpty, loadedIdsByWorkspace[wsJid]?.contains(sid) != true {
                unloadedActive[wsJid, default: []].insert(sid)
            }
        }
        unloadedActiveCountByWorkspace = unloadedActive.mapValues(\.count)
        let runs = byWorkspace(running)
        let orderedWorkspaces = HCWorkspaceHumanActivityPolicy.sortWorkspacesByHumanActivity(
            workspaces: store.workspaces,
            sessionsByWorkspace: sessions,
            localHumanInteractionMs: humanMaps.workspaces,
            customOrder: savedCustomOrder
        )
        sortedWorkspaces = orderedWorkspaces
        var activities: [String: HCWorkspaceHumanActivityPolicy.WorkspaceActivity] = [:]
        activities.reserveCapacity(orderedWorkspaces.count)
        var index: [String: HCWorkspaceAttentionCandidate] = [:]
        for workspace in orderedWorkspaces {
            let jid = workspace.jid
            let activity = HCWorkspaceHumanActivityPolicy.workspaceActivity(
                workspace: workspace,
                sessions: sessions[jid] ?? [],
                localHumanInteractionMs: humanMaps.workspaces[jid]
            )
            activities[jid] = activity
            let targets = waits[jid] ?? unread[jid] ?? runs[jid] ?? []
            let target = targets.lazy.compactMap { SessionAddress.split($0).sessionId }.first
            let fallbackMs = SidebarActivityCache.milliseconds(workspace.lastMessageTime)
                ?? SidebarActivityCache.milliseconds(workspace.addedAt) ?? 0
            index[jid] = HCWorkspaceAttentionCandidate(
                workspace: workspace,
                agentName: workspace.agentProfileId.flatMap { names[$0] } ?? workspace.agentProfileName,
                targetSessionId: target, waitingCount: waits[jid]?.count ?? 0,
                unreadCount: unread[jid]?.count ?? 0, isRunning: runs[jid] != nil,
                isArchived: archivedJids.contains(jid) && HCWorkspaceArchivePartition.canArchive(workspace),
                lastActivityMs: max(activity.humanTimestampMs, fallbackMs)
            )
        }
        activityByWorkspace = activities
        candidates = index
        let result = HCWorkspaceAttentionProjection.project(Array(index.values))
        attention = result
        isFiltering = HCWorkspaceSidebarFilterPolicy.isFilterActive(mode: mode, query: query)
        showsFilter = HCWorkspaceSidebarFilterPolicy.shouldShowFilterBar(
            totalWorkspaces: store.workspaces.count, hasAttention: !result.isEmpty,
            mode: mode, query: query, manualOpen: manualOpen
        )
        func matches(_ workspace: WorkspaceGroup) -> Bool {
            let candidate = index[workspace.jid]
            return HCWorkspaceSidebarFilterPolicy.matches(
                workspace: workspace, agentName: candidate?.agentName, mode: mode, query: query,
                isRunning: candidate?.isRunning == true, hasUnreadOrAttention: candidate?.primarySignal != nil,
                sessionMatchesQuery: matchedSessions.contains(workspace.jid)
            )
        }
        let partition = HCWorkspaceArchivePartition.partition(
            workspaces: orderedWorkspaces, archivedJids: archivedJids,
            isSearching: !query.isEmpty, matchesSearch: matches
        )
        groups = HCWorkspaceTopNFolding.groupByAgent(partition.active.filter(matches))
        archived = query.isEmpty ? partition.archived.filter(matches) : partition.matchingArchived
    }

    func orderedWorkspaces(customOrder: [String]) -> [WorkspaceGroup] {
        HCWorkspaceHumanActivityPolicy.sortWorkspacesByHumanActivity(
            workspaces: sortedWorkspaces,
            sessionsByWorkspace: sessionsSnapshot,
            localHumanInteractionMs: localWorkspaceInteractionMs,
            customOrder: customOrder
        )
    }

    func matchesWorkspaceHeader(_ workspace: WorkspaceGroup, query: String) -> Bool {
        HCWorkspaceSidebarFilterPolicy.matches(
            workspace: workspace, agentName: candidates[workspace.jid]?.agentName, mode: .all,
            query: query, isRunning: false, hasUnreadOrAttention: false
        )
    }

    func isActive(_ jid: String, session: SessionInfo) -> Bool {
        activeKeys.contains(SessionAddress.runtimeJid(workspaceJid: jid, sessionId: session.id))
    }

    func isRunningOrStopping(_ jid: String, session: SessionInfo) -> Bool {
        runningKeys.contains(SessionAddress.runtimeJid(workspaceJid: jid, sessionId: session.id))
    }

    func unloadedActiveSessionCount(in jid: String) -> Int {
        unloadedActiveCountByWorkspace[jid] ?? 0
    }

    func slice(_ group: HCWorkspaceAgentGroup, selected: String?, showAll: Bool) -> HCWorkspaceTopNSlice {
        HCWorkspaceTopNFolding.slice(
            workspaces: group.workspaces,
            selectedWorkspaceJid: selected,
            isHumanRunning: { humanRunningWorkspaces.contains($0) },
            hasHumanAttention: { humanAttentionWorkspaces.contains($0) },
            showAll: showAll,
            isFiltering: isFiltering,
            humanActivityTimestampMs: { activityByWorkspace[$0.jid]?.humanTimestampMs ?? 0 },
            hasHumanActivity: { activityByWorkspace[$0.jid]?.hasHumanActivity ?? false }
        )
    }
}

/// Cache only timestamps, never account data. Invalid dates still fall back to the added date.
@MainActor
private enum SidebarActivityCache {
    private static var values: [String: Int64] = [:]

    static func milliseconds(_ timestamp: String?) -> Int64? {
        guard let timestamp else { return nil }
        if let value = values[timestamp] { return value }
        guard let date = HCISO8601.date(from: timestamp) else { return nil }
        let value = Int64((date.timeIntervalSince1970 * 1_000).rounded())
        if values.count >= 512 { values.removeAll(keepingCapacity: true) }
        values[timestamp] = value
        return value
    }
}
