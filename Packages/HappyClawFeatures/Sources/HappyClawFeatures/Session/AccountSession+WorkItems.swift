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

    @discardableResult
    func loadWorkItem(id: String, includeMessages: Bool = true, messageLimit: Int = 10) async -> WorkItemsStore.RequestOutcome {
        await workItemsStore.requestDetail(id: id, scope: taskScope, preservesExistingMessages: !includeMessages) {
            guard apiClient != nil else { throw WorkItemsStore.RequestError.disconnected }
            return try await withManagementClient {
                // `WorkItemsStore.busyItemIDs` already deduplicates per-item requests; bypass
                // `inFlightGets` so dismissing the detail screen cancels the underlying transport immediately.
                try await $0.fetchWorkItemDetail(
                    id: id,
                    includeMessages: includeMessages,
                    messageLimit: messageLimit,
                    forceFresh: true
                )
            }
        }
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
        // Compare scalar `timeIntervalSinceReferenceDate` to avoid Xcode 27.2 weak `Date.>=` imports.
        guard !isClosed, workItemsStore.workspaceErrors[workspaceJid] == nil,
              let loaded = workItemsStore.lastLoaded(workspaceJid) else { return false }
        return loaded.timeIntervalSinceReferenceDate >= start.timeIntervalSinceReferenceDate
    }

    /// Stops a work item known to the store (a folded row in the conversation list). Nothing is
    /// changed before the server answers, so a failure has no optimistic state to roll back.
    @discardableResult
    func stopWorkItem(id: String) async -> WorkItemStopOutcome {
        guard let item = workItemsStore.item(id: id) else { return .unknown }
        switch await actOnWorkItem(item, approve: false) {
        case .succeeded: return .stopped
        case .busy: return .busy
        case .notSent: return .notSent
        case let .failed(message): return .failed(message)
        }
    }

    /// The conversation list's stop (fold line, orphan worker row): reports a failure in a toast,
    /// since the list shows no task detail where the error would otherwise appear.
    func stopWorkItemFromList(id: String) async {
        let outcome = await stopWorkItem(id: id)
        guard let message = outcome.failureMessage, !isClosed else { return }
        store.showToast(message)
    }

    @discardableResult
    func followupWorkItem(id: String, message: String, steer: Bool = true) async -> WorkItemsStore.RequestOutcome {
        guard taskScope.isActive, !isClosed else { return .notSent }
        let outcome = WorkItemRequestOutcomeBox()
        let action = taskScope.spawn { [weak self] in
            guard let self else { return }
            var delivered: WorkItemFollowupDelivery?
            outcome.value = await self.workItemsStore.followupItem(
                id: id, message: message, steer: steer, scope: self.taskScope,
                send: { text, isSteer in
                    guard self.apiClient != nil else { throw WorkItemsStore.RequestError.disconnected }
                    return try await self.withManagementClient {
                        try await $0.followupWorkItem(id: id, message: text, steer: isSteer)
                    }
                },
                refreshDetail: {
                    try await self.withManagementClient {
                        try await $0.fetchWorkItemDetail(id: id, includeMessages: true, messageLimit: 10, forceFresh: true)
                    }
                },
                onDelivery: { delivered = $0 }
            )
            if outcome.value == .succeeded, !self.isClosed {
                let toast = WorkItemPreviewPolicy.followupToastMessage(
                    for: delivered ?? (steer ? .steered : .queued)
                )
                self.store.showToast(toast)
            }
        }
        await action.value
        return outcome.value
    }

    @discardableResult
    func actOnWorkItem(_ item: WorkItem, approve: Bool) async -> WorkItemsStore.RequestOutcome {
        await actOnWorkItem(id: item.id, approve: approve)
    }

    @discardableResult
    func actOnWorkItem(id: String, approve: Bool) async -> WorkItemsStore.RequestOutcome {
        guard taskScope.isActive, !isClosed else { return .notSent }
        let outcome = WorkItemRequestOutcomeBox()
        let action = taskScope.spawn { [weak self] in
            guard let self else { return }
            outcome.value = await self.requestWorkItem(id: id) {
                try await $0.actOnWorkItem(id: id, approve: approve)
            }
        }
        await action.value
        return outcome.value
    }

    /// Executes a V2 versioned work-item notification action via `POST /api/work-items/:id/notification-action`
    /// (RFC-0002 §2.2). Never falls back to unversioned `/approve` or `/stop` on 404/405/409.
    @discardableResult
    func actOnWorkItemFromNotification(
        id: String,
        request body: WorkItemNotificationActionRequest
    ) async -> WorkItemNotificationEndpointOutcome {
        guard taskScope.isActive, !isClosed else { return .notSent }
        guard !workItemsStore.busyItemIDs.contains(id) else { return .busy }
        let box = WorkItemNotificationEndpointOutcomeBox()
        let action = taskScope.spawn { [weak self] in
            guard let self else { return }
            guard let client = self.apiClient else {
                box.value = .notSent
                return
            }
            guard self.workItemsStore.beginItemRequest(id) else {
                box.value = .busy
                return
            }
            defer { self.workItemsStore.endItemRequest(id) }
            do {
                let response = try await client.actOnWorkItemFromNotification(id: id, request: body)
                guard !self.isClosed, self.taskScope.isActive else {
                    box.value = .notSent
                    return
                }
                if let updated = response.item {
                    self.workItemsStore.merge(updated)
                }
                if response.success {
                    box.value = .succeeded
                } else {
                    box.value = .failed(response.code ?? "通知快捷操作未生效，请打开详情查看")
                }
            } catch let HappyClawAPIError.serverError(status, message, code, _, _) where status == 409 {
                let detail = message.isEmpty ? (code ?? "工作项状态已变更，请打开详情确认") : message
                box.value = .conflict(code: code, message: detail)
            } catch let HappyClawAPIError.serverError(status, _, _, _, _) where status == 404 || status == 405 {
                box.value = .unsupportedEndpoint
            } catch HappyClawAPIError.unauthorized {
                _ = self.store.closeAccountSession(reason: .expired, authError: "登录已失效，请重新登录。")
                box.value = .notSent
            } catch is CancellationError {
                box.value = .notSent
            } catch {
                box.value = .failed(error.localizedDescription)
            }
        }
        await action.value
        return box.value
    }

    @discardableResult
    private func requestWorkItem(
        id: String,
        _ fetch: @MainActor (HappyClawAPIClient) async throws -> WorkItem
    ) async -> WorkItemsStore.RequestOutcome {
        await workItemsStore.requestItem(id: id, scope: taskScope) {
            guard apiClient != nil else { throw WorkItemsStore.RequestError.disconnected }
            return try await withManagementClient(fetch)
        }
    }
}

enum WorkItemNotificationEndpointOutcome: Equatable, Sendable {
    case succeeded
    case busy
    case notSent
    case conflict(code: String?, message: String)
    case unsupportedEndpoint
    case failed(String)
}

@MainActor
private final class WorkItemNotificationEndpointOutcomeBox {
    var value: WorkItemNotificationEndpointOutcome = .notSent
}

/// Carries a request's outcome out of the scope's `Void` task.
@MainActor
private final class WorkItemRequestOutcomeBox {
    var value: WorkItemsStore.RequestOutcome = .notSent
}

/// What a stop request from the conversation list came to.
enum WorkItemStopOutcome: Equatable {
    case stopped
    /// The store does not know the item (a stale row): nothing was sent.
    case unknown
    /// The account closed or the request was cancelled: nothing to report.
    case notSent
    /// Another request for the item (loading its detail, approving it, stopping it) is still in
    /// flight, so this stop was not sent.
    case busy
    case failed(String)

    /// The toast for a stop that did not happen, `nil` when there is nothing to tell.
    var failureMessage: String? {
        switch self {
        case .stopped, .notSent:
            return nil
        case .busy:
            return "停止任务失败：该任务正在处理其他请求，请稍后再试"
        case .unknown:
            return "停止任务失败：任务信息还没加载，请刷新后重试"
        case let .failed(message):
            let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty ? "停止任务失败，请稍后重试" : "停止任务失败：\(detail)"
        }
    }
}
