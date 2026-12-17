import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession

@MainActor
extension AccountSession {
    static let maxWorkspaceWorkItemsConcurrency = 3

    /// Eligible workspaces for cross-workspace work-item queries:
    /// multi-task workspaces plus any workspace that already owns known work items.
    func eligibleWorkItemWorkspaceJids() -> [String] {
        guard !isClosed, store.currentUser?.role != "guest" else { return [] }
        var ordered: [String] = []
        var seen = Set<String>()
        for ws in store.workspaces where ws.workMode == "multi" && !ws.jid.isEmpty {
            if seen.insert(ws.jid).inserted {
                ordered.append(ws.jid)
            }
        }
        var extraJids = Set<String>()
        for item in workItemsStore.needsMeItems {
            if let jid = item.workspaceJid, !jid.isEmpty { extraJids.insert(jid) }
        }
        for (jid, items) in workItemsStore.itemsByWorkspace where !jid.isEmpty && !items.isEmpty {
            extraJids.insert(jid)
        }
        for item in workItemsStore.detailsByID.values {
            if let jid = item.workspaceJid, !jid.isEmpty { extraJids.insert(jid) }
        }
        for jid in extraJids.sorted() where seen.insert(jid).inserted {
            ordered.append(jid)
        }
        return ordered
    }

    func loadWorkspaceWorkItems(
        workspaceJid: String,
        force: Bool = false,
        ignoreNotFoundOrForbidden: Bool = false
    ) async {
        let client = apiClient
        await workItemsStore.loadWorkspace(
            workspaceJid,
            force: force,
            ignoreNotFoundOrForbidden: ignoreNotFoundOrForbidden,
            scope: taskScope,
            client: client,
            canLoad: { [weak self] in
                guard let self, !self.isClosed else { return false }
                guard self.apiClient === client, self.store.currentUser?.role != "guest" else { return false }
                if ignoreNotFoundOrForbidden {
                    return true
                }
                if self.store.workspaces.first(where: { $0.jid == workspaceJid })?.workMode == "multi" {
                    return true
                }
                return self.workItemsStore.hasKnownItems(in: workspaceJid)
            },
            onUnauthorized: { [weak self] in
                _ = self?.store.closeAccountSession(reason: .expired, authError: "登录已失效，请重新登录。")
            }
        )
    }

    /// Concurrently loads work items across all eligible workspaces with bounded concurrency (<= 3).
    /// Individual workspace 403/404 responses are silently skipped without interrupting sibling workspaces.
    func loadAllWorkspaceWorkItems(force: Bool = false) async {
        guard taskScope.isActive, !isClosed, apiClient != nil, store.currentUser?.role != "guest" else { return }
        let targets = eligibleWorkItemWorkspaceJids()
        guard !targets.isEmpty else { return }
        await loadWorkspaceWorkItems(workspaceJids: targets, force: force, ignoreNotFoundOrForbidden: true)
    }

    /// Refreshes both `GET /api/work-items?needs=me` (via overview) and all eligible workspaces'
    /// full work-item lists, plus any additional workspace discovered by `needs=me`.
    func loadWorkItemsQueue(force: Bool = false) async {
        guard taskScope.isActive, !isClosed else { return }
        if store.workspaces.isEmpty {
            await store.refreshWorkspaces()
            guard taskScope.isActive, !isClosed, !Task.isCancelled else { return }
        }
        let initialTargets = Set(eligibleWorkItemWorkspaceJids())
        async let overview: Void = store.loadAutomationsAndWorkItemsIfNeeded(force: force)
        async let workspaces: Void = loadAllWorkspaceWorkItems(force: force)
        _ = await (overview, workspaces)
        guard taskScope.isActive, !isClosed, !Task.isCancelled, store.currentUser?.role != "guest" else { return }
        let newlyDiscovered = Set(workItemsStore.needsMeItems.compactMap(\.workspaceJid).filter { !$0.isEmpty })
            .subtracting(initialTargets)
            .sorted()
        if !newlyDiscovered.isEmpty {
            await loadWorkspaceWorkItems(
                workspaceJids: newlyDiscovered,
                force: force,
                ignoreNotFoundOrForbidden: true
            )
        }
    }

    private func loadWorkspaceWorkItems(
        workspaceJids: [String],
        force: Bool,
        ignoreNotFoundOrForbidden: Bool
    ) async {
        guard !workspaceJids.isEmpty, taskScope.isActive, !isClosed, !Task.isCancelled else { return }
        workItemsStore.beginBatchLoad()
        defer { workItemsStore.endBatchLoad() }

        let limit = Self.maxWorkspaceWorkItemsConcurrency
        await withTaskGroup(of: Void.self) { group in
            var iterator = workspaceJids.makeIterator()
            for _ in 0..<min(limit, workspaceJids.count) {
                guard !Task.isCancelled, !isClosed, let jid = iterator.next() else { break }
                group.addTask { [weak self] in
                    guard let self else { return }
                    await self.loadWorkspaceWorkItems(
                        workspaceJid: jid,
                        force: force,
                        ignoreNotFoundOrForbidden: ignoreNotFoundOrForbidden
                    )
                }
            }
            while await group.next() != nil {
                if Task.isCancelled || isClosed {
                    group.cancelAll()
                    break
                }
                if let nextJid = iterator.next() {
                    group.addTask { [weak self] in
                        guard let self else { return }
                        await self.loadWorkspaceWorkItems(
                            workspaceJid: nextJid,
                            force: force,
                            ignoreNotFoundOrForbidden: ignoreNotFoundOrForbidden
                        )
                    }
                }
            }
        }
    }

    func loadWorkItem(id: String) async {
        await requestWorkItem(id: id) { try await $0.fetchWorkItem(id: id) }
    }

    /// Loads a workspace's work items because the conversation list shows workers it has no item
    /// for. Returns whether the load was answered (a 403 / 404 counts); `false` when nothing could
    /// be sent (closed, not connected) or the load failed, so the list asks again later.
    func loadWorkItemsForListedWorkers(workspaceJid: String) async -> Bool {
        guard !isClosed, apiClient != nil else { return false }
        let start = Date()
        await loadWorkspaceWorkItems(workspaceJid: workspaceJid, ignoreNotFoundOrForbidden: true)
        // Answered only when a load finished after this request: a throttled call that merely
        // scheduled a later load did not answer it.
        guard !isClosed, workItemsStore.workspaceErrors[workspaceJid] == nil,
              let loaded = workItemsStore.lastLoaded(workspaceJid) else { return false }
        return loaded >= start
    }

    /// Stops a work item known to the store (a folded row in the conversation list). Nothing is
    /// changed before the server answers, so a failure has no optimistic state to roll back.
    @discardableResult
    func stopWorkItem(id: String) async -> WorkItemStopOutcome {
        guard let item = workItemsStore.item(id: id) else { return .unknown }
        guard taskScope.isActive, !isClosed else { return .notSent }
        // A stop already in flight answers for this one; its outcome is reported there.
        guard !workItemsStore.busyItemIDs.contains(id) else { return .alreadyInFlight }
        await actOnWorkItem(item, approve: false)
        guard taskScope.isActive, !isClosed else { return .notSent }
        if let message = workItemsStore.detailErrors[id] { return .failed(message) }
        return .stopped
    }

    /// The conversation list's stop (fold line, orphan worker row): reports a failure in a toast,
    /// since the list shows no task detail where the error would otherwise appear.
    func stopWorkItemFromList(id: String) async {
        let outcome = await stopWorkItem(id: id)
        guard let message = outcome.failureMessage, !isClosed else { return }
        store.showToast(message)
    }

    func actOnWorkItem(_ item: WorkItem, approve: Bool) async {
        guard taskScope.isActive, !isClosed else { return }
        let action = taskScope.spawn { [weak self] in
            await self?.requestWorkItem(id: item.id) { try await $0.actOnWorkItem(id: item.id, approve: approve) }
        }
        await action.value
    }

    private func requestWorkItem(id: String, _ fetch: @MainActor (HappyClawAPIClient) async throws -> WorkItem) async {
        await workItemsStore.requestItem(id: id, scope: taskScope) {
            guard apiClient != nil else { throw WorkItemsStore.RequestError.disconnected }
            return try await withManagementClient(fetch)
        }
    }
}

/// What a stop request from the conversation list came to.
enum WorkItemStopOutcome: Equatable {
    case stopped
    /// The store does not know the item (a stale row): nothing was sent.
    case unknown
    /// The account closed or its tasks stopped: nothing to report.
    case notSent
    /// Another stop of the same item is still waiting on the server.
    case alreadyInFlight
    case failed(String)

    /// The toast for a stop that did not happen, `nil` when there is nothing to tell.
    var failureMessage: String? {
        switch self {
        case .stopped, .notSent, .alreadyInFlight:
            return nil
        case .unknown:
            return "停止任务失败：任务信息还没加载，请刷新后重试"
        case let .failed(message):
            let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty ? "停止任务失败，请稍后重试" : "停止任务失败：\(detail)"
        }
    }
}
