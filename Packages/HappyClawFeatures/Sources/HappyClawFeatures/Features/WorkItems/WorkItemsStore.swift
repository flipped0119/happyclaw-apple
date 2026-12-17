import Foundation
import Observation
import os
import HappyClawCore
import HappyClawKit
import HappyClawSession

/// 工作项队列和按工作区的委派快照由账号共享。窗口只持有选中工作区、会话和筛选条件。
@MainActor
@Observable
final class WorkItemsStore {
    @MainActor
    private final class Read {
        let id: UUID
        let task: Task<Void, Never>
        var waiters: Set<UUID> = []

        init(id: UUID, task: Task<Void, Never>) {
            self.id = id
            self.task = task
        }
    }

    private static let logger = Logger(subsystem: "io.happyclaw", category: "work-items")

    /// Items requiring the current user's action (`GET /api/work-items?needs=me` + matching WS updates).
    /// Feeds `PendingInbox`, app badge counts, and `waitingAnswerKeys` without being polluted by
    /// background `working`/`ended` updates.
    private(set) var needsMeItems: [WorkItem] = []

    /// Alias kept for existing inbox/cache callers so they always read `needsMeItems`.
    var items: [WorkItem] { needsMeItems }

    private(set) var detailsByID: [String: WorkItem] = [:]
    private(set) var itemsByWorkspace: [String: [WorkItem]] = [:]
    private(set) var ungroupedItemsByID: [String: WorkItem] = [:]

    enum RequestError: LocalizedError {
        case disconnected
        var errorDescription: String? { "尚未连接服务器" }
    }

    private(set) var workspaceErrors: [String: String] = [:]
    private(set) var detailErrors: [String: String] = [:]
    private(set) var busyItemIDs: Set<String> = []
    private(set) var waitingAnswerKeys: Set<String> = []
    private(set) var isLoadingAllWorkspaces: Bool = false

    @ObservationIgnored private var reads: [String: Read] = [:]
    @ObservationIgnored private(set) var trailingTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastLoadedAt: [String: Date] = [:]
    @ObservationIgnored private var activeBatchLoads: Int = 0
    @ObservationIgnored var throttleInterval: TimeInterval = 1.5

    /// Cross-workspace deduplicated view of all known work items, sorted by `updatedAt` descending.
    var allItems: [WorkItem] {
        WorkItemPolicy.aggregate(
            workspaceItems: Array(itemsByWorkspace.values),
            needsMeItems: needsMeItems,
            ungroupedItems: Array(ungroupedItemsByID.values),
            latestByID: detailsByID
        )
    }

    func filteredItems(
        by filter: WorkItemFilter,
        workspaceJid: String? = nil,
        query: String = "",
        workspaceNamesByJid: [String: String] = [:]
    ) -> [WorkItem] {
        WorkItemPolicy.filter(
            allItems,
            by: filter,
            workspaceJid: workspaceJid,
            query: query,
            workspaceNamesByJid: workspaceNamesByJid
        )
    }

    func item(id: String) -> WorkItem? {
        detailsByID[id] ?? needsMeItems.first(where: { $0.id == id })
    }

    func hasKnownItems(in workspaceJid: String) -> Bool {
        if let list = itemsByWorkspace[workspaceJid], !list.isEmpty {
            return true
        }
        return needsMeItems.contains(where: { $0.workspaceJid == workspaceJid })
    }

    func beginBatchLoad() {
        activeBatchLoads += 1
        isLoadingAllWorkspaces = true
    }

    func endBatchLoad() {
        activeBatchLoads = max(0, activeBatchLoads - 1)
        isLoadingAllWorkspaces = activeBatchLoads > 0
    }

    /// Applies a `GET /api/work-items?needs=me` snapshot without wiping `itemsByWorkspace`.
    func applyOverview(_ snapshot: [WorkItem]) {
        var seen = Set<String>()
        var nextNeedsMe: [WorkItem] = []
        for incoming in snapshot {
            let resolved = keepNewestDetail(incoming)
            if let jid = resolved.workspaceJid, !jid.isEmpty, var existingWs = itemsByWorkspace[jid],
               let idx = existingWs.firstIndex(where: { $0.id == resolved.id }) {
                existingWs[idx] = resolved
                itemsByWorkspace[jid] = existingWs
            }
            guard seen.insert(resolved.id).inserted else { continue }
            // If a newer live update already superseded a stale `needs=me` row and moved it out
            // of a human-attention stage (e.g. approved -> working or ended), do not resurrect it.
            let supersededByLive = resolved != incoming
            if supersededByLive && !WorkItemPolicy.needsPerson(resolved) {
                continue
            }
            nextNeedsMe.append(resolved)
        }
        needsMeItems = nextNeedsMe
        updateWaitingAnswerKeys()
    }

    /// Merges a single live update (WS `work_item_updated`, detail fetch, approve/stop response).
    /// Only items needing human attention enter `needsMeItems`; running/ended items update
    /// `detailsByID` and `itemsByWorkspace` without polluting the pending inbox.
    func merge(_ incoming: WorkItem) {
        let item = keepNewestDetail(incoming)
        needsMeItems.removeAll { $0.id == item.id }
        if WorkItemPolicy.needsPerson(item) {
            needsMeItems.insert(item, at: 0)
            needsMeItems = WorkItemPolicy.sortByUpdatedAtDescending(needsMeItems)
        }

        if let jid = item.workspaceJid, !jid.isEmpty {
            ungroupedItemsByID.removeValue(forKey: item.id)
            var workspaceItems = itemsByWorkspace[jid] ?? []
            workspaceItems.removeAll { $0.id == item.id }
            workspaceItems.append(item)
            itemsByWorkspace[jid] = workspaceItems
        } else {
            ungroupedItemsByID[item.id] = item
        }
        updateWaitingAnswerKeys()
    }

    func reset() {
        for read in reads.values { read.task.cancel() }
        for trailing in trailingTasks.values { trailing.cancel() }
        reads = [:]
        trailingTasks = [:]
        lastLoadedAt = [:]
        activeBatchLoads = 0
        isLoadingAllWorkspaces = false
        needsMeItems = []
        detailsByID = [:]
        itemsByWorkspace = [:]
        ungroupedItemsByID = [:]
        workspaceErrors = [:]
        detailErrors = [:]
        busyItemIDs = []
        waitingAnswerKeys = []
    }

    func requestItem(id: String, scope: AccountTaskScope, fetch: @MainActor () async throws -> WorkItem) async {
        guard scope.isActive, busyItemIDs.insert(id).inserted else { return }
        detailErrors[id] = nil
        defer { if !scope.isClosed { busyItemIDs.remove(id) } }
        do {
            let item = try await fetch()
            guard scope.isActive else { return }
            merge(item)
        } catch is CancellationError {
            return
        } catch {
            guard scope.isActive else { return }
            if let apiError = error as? HappyClawAPIError, apiError.knownCode == .conflict || apiError.statusCode == 409 {
                detailErrors[id] = "内容已被其他会话修改。请重新加载最新版本后再编辑。"
            } else {
                detailErrors[id] = error.localizedDescription
            }
        }
    }

    /// 各窗口的普通请求共享在途读取；显式刷新可绕开旧请求。消息触发的刷新保留尾沿节流。
    func loadWorkspace(
        _ workspaceJid: String,
        force: Bool,
        ignoreNotFoundOrForbidden: Bool = false,
        scope: AccountTaskScope,
        client: HappyClawAPIClient?,
        canLoad: @escaping @MainActor () -> Bool,
        onUnauthorized: @escaping @MainActor () -> Void
    ) async {
        guard scope.isActive, !Task.isCancelled else { return }
        guard canLoad() else {
            reads.removeValue(forKey: workspaceJid)?.task.cancel()
            trailingTasks.removeValue(forKey: workspaceJid)?.cancel()
            workspaceErrors[workspaceJid] = nil
            return
        }
        guard let client else { return }
        if !force, let read = reads[workspaceJid] {
            await awaitRead(read)
            return
        }
        if !force, let last = lastLoadedAt[workspaceJid] {
            let remaining = throttleInterval - Date().timeIntervalSince(last)
            if remaining > 0 {
                if trailingTasks[workspaceJid] == nil {
                    trailingTasks[workspaceJid] = scope.spawn { [weak self] in
                        do { try await Task.sleep(for: .seconds(remaining)) } catch { return }
                        guard let self, scope.isActive else { return }
                        self.trailingTasks[workspaceJid] = nil
                        await self.loadWorkspace(
                            workspaceJid,
                            force: true,
                            ignoreNotFoundOrForbidden: ignoreNotFoundOrForbidden,
                            scope: scope,
                            client: client,
                            canLoad: canLoad,
                            onUnauthorized: onUnauthorized
                        )
                    }
                }
                return
            }
        }

        trailingTasks.removeValue(forKey: workspaceJid)?.cancel()
        reads.removeValue(forKey: workspaceJid)?.task.cancel()
        let id = UUID()
        let task = scope.spawn { [weak self] in
            guard let self else { return }
            defer { if self.reads[workspaceJid]?.id == id { self.reads[workspaceJid] = nil } }
            do {
                let fetched = try await client.fetchWorkspaceWorkItems(workspaceJid: workspaceJid, limit: 50, forceFresh: force)
                guard scope.isActive, self.reads[workspaceJid]?.id == id, canLoad() else { return }
                let resolved = self.keepNewestDetails(in: fetched)
                self.itemsByWorkspace[workspaceJid] = resolved
                self.reconcileNeedsMe(withWorkspaceItems: resolved)
                self.workspaceErrors[workspaceJid] = nil
                self.lastLoadedAt[workspaceJid] = Date()
            } catch is CancellationError {
                return
            } catch let error as URLError where error.code == .cancelled {
                return
            } catch HappyClawAPIError.unauthorized {
                guard scope.isActive, self.reads[workspaceJid]?.id == id, canLoad() else { return }
                onUnauthorized()
            } catch let apiError as HappyClawAPIError
                where ignoreNotFoundOrForbidden && (apiError.statusCode == 403 || apiError.statusCode == 404) {
                guard scope.isActive, self.reads[workspaceJid]?.id == id else { return }
                self.workspaceErrors[workspaceJid] = nil
                self.lastLoadedAt[workspaceJid] = Date()
            } catch {
                guard scope.isActive, self.reads[workspaceJid]?.id == id, canLoad() else { return }
                Self.logger.error("工作区工作项加载失败：\(error.localizedDescription, privacy: .private)")
                self.workspaceErrors[workspaceJid] = "后台任务状态加载失败：\(error.localizedDescription)"
            }
        }
        let read = Read(id: id, task: task)
        reads[workspaceJid] = read
        await awaitRead(read)
    }

    private func awaitRead(_ read: Read) async {
        let waiterID = UUID()
        let task = read.task
        read.waiters.insert(waiterID)
        await withTaskCancellationHandler {
            await task.value
            read.waiters.remove(waiterID)
        } onCancel: {
            Task { @MainActor in
                read.waiters.remove(waiterID)
                if read.waiters.isEmpty {
                    task.cancel()
                }
            }
        }
    }

    private func reconcileNeedsMe(withWorkspaceItems workspaceItems: [WorkItem]) {
        guard !needsMeItems.isEmpty, !workspaceItems.isEmpty else { return }
        let byID = Dictionary(workspaceItems.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        var mutated = false
        var updated: [WorkItem] = []
        updated.reserveCapacity(needsMeItems.count)
        for existing in needsMeItems {
            if let fresh = byID[existing.id] {
                if WorkItemPolicy.needsPerson(fresh) {
                    if fresh != existing { mutated = true }
                    updated.append(fresh)
                } else {
                    mutated = true
                }
            } else {
                updated.append(existing)
            }
        }
        if mutated {
            needsMeItems = updated
            updateWaitingAnswerKeys()
        }
    }

    private func keepNewestDetails(in snapshot: [WorkItem]) -> [WorkItem] {
        var seen = Set<String>()
        // 即便服务端返回重复 ID，也只发布一个稳定的列表行。
        for item in snapshot { _ = keepNewestDetail(item) }
        return snapshot.compactMap { item in
            seen.insert(item.id).inserted ? detailsByID[item.id] : nil
        }
    }

    private func keepNewestDetail(_ item: WorkItem) -> WorkItem {
        if let live = detailsByID[item.id], WorkItemPolicy.isStrictlyNewer(live, than: item) {
            return live
        }
        detailsByID[item.id] = item
        return item
    }

    private func updateWaitingAnswerKeys() {
        let next = Set(needsMeItems.compactMap { item -> String? in
            guard !item.isEnded, item.stage == "answer", let jid = item.workspaceJid, let sid = item.agentId else { return nil }
            return SessionAddress.runtimeJid(workspaceJid: jid, sessionId: sid)
        })
        if next != waitingAnswerKeys { waitingAnswerKeys = next }
    }
}
