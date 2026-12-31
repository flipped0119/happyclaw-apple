import Foundation
import Observation
import os
import HappyClawCore
import HappyClawKit
import HappyClawSession

/// Per-workspace observable revision counter so a workspace's background dock observes ONLY
/// mutations to its own `itemsByWorkspace[jid]` and never recomputes for sibling workspaces.
@MainActor
@Observable
final class WorkspaceWorkItemsRevisionCell {
    private(set) var revision: UInt64 = 0

    func bump() {
        revision &+= 1
    }
}

/// 工作项队列和按工作区的委派快照由账号共享。窗口只持有选中工作区、会话和筛选条件。
@MainActor
@Observable
final class WorkItemsStore {
    @MainActor
    private final class Read {
        let id: UUID
        let workspaceJid: String
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<Void, Never>] = [:]
        var isFinished = false

        init(id: UUID, workspaceJid: String) {
            self.id = id
            self.workspaceJid = workspaceJid
        }

        func finish() {
            guard !isFinished else { return }
            isFinished = true
            let pending = waiters
            waiters.removeAll()
            for continuation in pending.values {
                continuation.resume()
            }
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
    private(set) var eventsByID: [String: [WorkItemEvent]] = [:]
    private(set) var recentMessagesByID: [String: [WorkItemMessageExcerpt]] = [:]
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
    /// Cached cross-workspace deduplicated view of all known work items, sorted by `updatedAt` descending.
    private(set) var allItems: [WorkItem] = []
    /// Precomputed presentations (including cleaned Markdown previews) keyed by item ID and
    /// paired with the exact `WorkItem` snapshot so stale lookups never slip through.
    /// `@ObservationIgnored` avoids spurious cross-workspace invalidations when callers already
    /// read `WorkItem` values from observed store properties (`allItems`, `detailsByID`).
    @ObservationIgnored private var cachedPresentations: [String: (item: WorkItem, presentation: WorkItemPresentation)] = [:]
    var presentationsByID: [String: WorkItemPresentation] {
        cachedPresentations.mapValues(\.presentation)
    }
    /// Bumps whenever `allItems` changes, so readers can cache derived indexes cheaply.
    private(set) var allItemsRevision: UInt64 = 0
    /// Defensive marker bumped on `reset()` so a feed model reusing the same store instance
    /// drops stale work-item cooldowns immediately (normal sign-out replaces the store instance).
    private(set) var lastResetRevision: UInt64 = 0

    @ObservationIgnored private var reads: [String: Read] = [:]
    @ObservationIgnored private(set) var trailingTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastLoadedAt: [String: Date] = [:]
    @ObservationIgnored private var activeBatchLoads: Int = 0
    @ObservationIgnored var throttleInterval: TimeInterval = 1.5
    @ObservationIgnored private var workspaceRevisionCells: [String: WorkspaceWorkItemsRevisionCell] = [:]

    func workspaceRevisionCell(for workspaceJid: String) -> WorkspaceWorkItemsRevisionCell {
        if let existing = workspaceRevisionCells[workspaceJid] {
            return existing
        }
        let created = WorkspaceWorkItemsRevisionCell()
        workspaceRevisionCells[workspaceJid] = created
        return created
    }

    private func setWorkspaceItems(_ next: [WorkItem], for workspaceJid: String) {
        if itemsByWorkspace[workspaceJid] != next {
            itemsByWorkspace[workspaceJid] = next
            workspaceRevisionCell(for: workspaceJid).bump()
        }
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

    /// Returns the precomputed presentation when `item` matches the cached snapshot; otherwise computes fresh.
    func presentation(for item: WorkItem) -> WorkItemPresentation {
        if let cached = cachedPresentations[item.id], cached.item == item {
            return cached.presentation
        }
        return WorkItemPolicy.presentation(for: item)
    }

    func hasKnownItems(in workspaceJid: String) -> Bool {
        if let list = itemsByWorkspace[workspaceJid], !list.isEmpty {
            return true
        }
        if needsMeItems.contains(where: { $0.workspaceJid == workspaceJid }) {
            return true
        }
        return detailsByID.values.contains(where: { $0.workspaceJid == workspaceJid })
    }

    /// When the workspace's work items last finished loading (a 403 / 404 included).
    func lastLoaded(_ workspaceJid: String) -> Date? { lastLoadedAt[workspaceJid] }

    func activeWaiterCount(for workspaceJid: String) -> Int {
        reads[workspaceJid]?.waiters.count ?? 0
    }

    func beginBatchLoad() {
        activeBatchLoads += 1
        isLoadingAllWorkspaces = true
    }

    func endBatchLoad() {
        activeBatchLoads = max(0, activeBatchLoads - 1)
        isLoadingAllWorkspaces = activeBatchLoads > 0
    }

    /// Hydrates legacy or current disk cache (`HCStateCache("work_items")`):
    /// items needing human attention enter `needsMeItems`, while legacy cached running/ended items
    /// are preserved under their workspace/ungrouped bucket without polluting `PendingInbox`.
    func seedCachedOverview(_ cached: [WorkItem]) {
        var needsMe: [WorkItem] = []
        for raw in cached {
            let resolved = keepNewestDetail(raw)
            if WorkItemPolicy.needsPerson(resolved) {
                needsMe.append(resolved)
            } else if let jid = resolved.workspaceJid, !jid.isEmpty {
                var wsItems = itemsByWorkspace[jid] ?? []
                wsItems.removeAll { $0.id == resolved.id }
                wsItems.append(resolved)
                setWorkspaceItems(wsItems, for: jid)
            } else {
                ungroupedItemsByID[resolved.id] = resolved
            }
        }
        applyOverview(needsMe)
    }

    /// Applies a `GET /api/work-items?needs=me` snapshot without wiping `itemsByWorkspace`.
    func applyOverview(_ snapshot: [WorkItem]) {
        var seen = Set<String>()
        var nextNeedsMe: [WorkItem] = []
        for incoming in snapshot {
            let (resolved, supersededByLive) = resolveIncomingDetail(incoming)
            if let jid = resolved.workspaceJid, !jid.isEmpty, var existingWs = itemsByWorkspace[jid],
               let idx = existingWs.firstIndex(where: { $0.id == resolved.id }) {
                existingWs[idx] = resolved
                setWorkspaceItems(existingWs, for: jid)
            }
            guard seen.insert(resolved.id).inserted else { continue }
            guard !WorkItemPolicy.isEnded(resolved) else { continue }
            // If a strictly newer live update already superseded a stale `needs=me` row and moved it out
            // of a human-attention stage (e.g. approved -> working or ended), do not resurrect it.
            if supersededByLive && !WorkItemPolicy.needsPerson(resolved) {
                continue
            }
            nextNeedsMe.append(resolved)
        }
        if nextNeedsMe != needsMeItems {
            needsMeItems = nextNeedsMe
        }
        updateWaitingAnswerKeys()
        rebuildAllItems()
    }

    /// Merges a single live update (WS `work_item_updated`, detail fetch, approve/stop response).
    /// Only items needing human attention enter `needsMeItems`; running/ended items update
    /// `detailsByID` and `itemsByWorkspace` without polluting the pending inbox.
    func merge(_ incoming: WorkItem) {
        let item = keepNewestDetail(incoming)
        var nextNeedsMe = needsMeItems
        nextNeedsMe.removeAll { $0.id == item.id }
        if WorkItemPolicy.needsPerson(item) {
            nextNeedsMe.insert(item, at: 0)
            nextNeedsMe = WorkItemPolicy.sortByUpdatedAtDescending(nextNeedsMe)
        }
        if nextNeedsMe != needsMeItems {
            needsMeItems = nextNeedsMe
        }

        if let jid = item.workspaceJid, !jid.isEmpty {
            ungroupedItemsByID.removeValue(forKey: item.id)
            var workspaceItems = itemsByWorkspace[jid] ?? []
            workspaceItems.removeAll { $0.id == item.id }
            workspaceItems.append(item)
            setWorkspaceItems(workspaceItems, for: jid)
        } else {
            ungroupedItemsByID[item.id] = item
        }
        updateWaitingAnswerKeys()
        rebuildAllItems()
    }

    func reset() {
        for read in reads.values {
            read.task?.cancel()
            read.finish()
        }
        for trailing in trailingTasks.values { trailing.cancel() }
        reads = [:]
        trailingTasks = [:]
        lastLoadedAt = [:]
        activeBatchLoads = 0
        isLoadingAllWorkspaces = false
        needsMeItems = []
        detailsByID = [:]
        recentMessagesByID = [:]
        eventsByID = [:]
        itemsByWorkspace = [:]
        for cell in workspaceRevisionCells.values { cell.bump() }
        ungroupedItemsByID = [:]
        allItems = []
        cachedPresentations = [:]
        allItemsRevision &+= 1
        lastResetRevision = allItemsRevision
        workspaceErrors = [:]
        detailErrors = [:]
        busyItemIDs = []
        waitingAnswerKeys = []
    }

    /// What one item request came to, so a caller need not infer it from shared state.
    enum RequestOutcome: Equatable {
        case succeeded
        /// Another request for the item (a read or an action) is still in flight: nothing was sent.
        case busy
        /// The account closed or the request was cancelled before an answer.
        case notSent
        case failed(String)
    }

    func beginItemRequest(_ id: String) -> Bool {
        guard busyItemIDs.insert(id).inserted else { return false }
        detailErrors[id] = nil
        return true
    }

    func endItemRequest(_ id: String) {
        busyItemIDs.remove(id)
    }

    func setDetailError(_ message: String, for id: String) {
        detailErrors[id] = message
    }

    func applyDetailPayload(
        _ detail: WorkItemDetailPayload, for id: String,
        preservesExistingMessages: Bool = false, preservesExistingEvents: Bool = false
    ) {
        let isStale = detailsByID[id].map { WorkItemPolicy.isStrictlyNewer($0, than: detail.item) } ?? false
        merge(detail.item)
        // A newer WS snapshot has neither collection. A late GET can still seed an empty cache.
        func shouldWrite<T>(_ incoming: [T], over cached: [T]?, preserve: Bool) -> Bool {
            if isStale { return !incoming.isEmpty && (cached?.isEmpty ?? true) }
            return !preserve || !incoming.isEmpty
        }
        if shouldWrite(detail.recentMessages, over: recentMessagesByID[id], preserve: preservesExistingMessages) {
            var seen = Set<String>()
            recentMessagesByID[id] = detail.recentMessages.filter { seen.insert($0.id).inserted }
        }
        if shouldWrite(detail.events, over: eventsByID[id], preserve: preservesExistingEvents) {
            eventsByID[id] = WorkItemEvent.deduplicatedKeepingLatest(detail.events)
        }
    }

    @discardableResult
    func requestItem(id: String, scope: AccountTaskScope, fetch: @MainActor () async throws -> WorkItem) async -> RequestOutcome {
        await requestDetail(id: id, scope: scope, preservesExistingMessages: true, preservesExistingEvents: true) {
            WorkItemDetailPayload(item: try await fetch(), recentMessages: [])
        }
    }

    @discardableResult
    func requestDetail(
        id: String,
        scope: AccountTaskScope,
        preservesExistingMessages: Bool = false,
        preservesExistingEvents: Bool = false,
        fetch: @MainActor () async throws -> WorkItemDetailPayload
    ) async -> RequestOutcome {
        guard scope.isActive else { return .notSent }
        guard beginItemRequest(id) else { return .busy }
        defer { if !scope.isClosed { endItemRequest(id) } }
        do {
            let detail = try await fetch()
            guard scope.isActive else { return .notSent }
            applyDetailPayload(
                detail, for: id, preservesExistingMessages: preservesExistingMessages,
                preservesExistingEvents: preservesExistingEvents
            )
            return .succeeded
        } catch is CancellationError {
            return .notSent
        } catch {
            guard scope.isActive else { return .notSent }
            let message: String
            if let apiError = error as? HappyClawAPIError, apiError.knownCode == .conflict || apiError.statusCode == 409 {
                message = "内容已被其他会话修改。请重新加载最新版本后再编辑。"
            } else {
                message = error.localizedDescription
            }
            detailErrors[id] = message
            return .failed(message)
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
            if let existing = reads.removeValue(forKey: workspaceJid) {
                existing.task?.cancel()
                existing.finish()
            }
            trailingTasks.removeValue(forKey: workspaceJid)?.cancel()
            workspaceErrors[workspaceJid] = nil
            return
        }
        guard let client else { return }
        if !force, let read = reads[workspaceJid], !read.isFinished, read.task?.isCancelled != true {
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
        if let superseded = reads.removeValue(forKey: workspaceJid) {
            superseded.task?.cancel()
            superseded.finish()
        }
        let id = UUID()
        let read = Read(id: id, workspaceJid: workspaceJid)
        let task = scope.spawnKeyed(
            "work-items-ws-\(workspaceJid)",
            onFinish: { [weak self] in
                if let self, self.reads[workspaceJid]?.id == id {
                    self.reads[workspaceJid] = nil
                }
                read.finish()
            }
        ) { [weak self] in
            guard let self else { return }
            do {
                // WorkItemsStore owns per-workspace coalescing and waiter cancellation, so pass
                // `forceFresh: true` to bypass HappyClawAPIClient's un-cancellable `inFlightGets`
                // wrapper and propagate cancellation directly to the transport.
                let fetched = try await client.fetchWorkspaceWorkItems(workspaceJid: workspaceJid, limit: 50, forceFresh: true)
                guard scope.isActive, self.reads[workspaceJid]?.id == id, canLoad() else { return }
                let resolved = self.keepNewestDetails(in: fetched)
                self.setWorkspaceItems(resolved, for: workspaceJid)
                for item in resolved {
                    self.ungroupedItemsByID.removeValue(forKey: item.id)
                }
                self.reconcileNeedsMe(withWorkspaceItems: resolved)
                self.rebuildAllItems()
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
        read.task = task
        reads[workspaceJid] = read
        await awaitRead(read)
    }

    /// Awaits `read` while allowing each caller to exit immediately on cancellation without
    /// aborting a shared read that still has other active waiters. Once the last waiter leaves,
    /// the read is evicted from `reads` immediately and its underlying task is cancelled.
    private func awaitRead(_ read: Read) async {
        guard !read.isFinished else { return }
        if Task.isCancelled {
            cancelReadIfOrphaned(read)
            return
        }
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if read.isFinished || Task.isCancelled {
                    continuation.resume()
                    cancelReadIfOrphaned(read)
                    return
                }
                read.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let continuation = read.waiters.removeValue(forKey: waiterID) else { return }
                continuation.resume()
                self?.cancelReadIfOrphaned(read)
            }
        }
    }

    private func cancelReadIfOrphaned(_ read: Read) {
        guard !read.isFinished, read.waiters.isEmpty else { return }
        if reads[read.workspaceJid]?.id == read.id {
            reads[read.workspaceJid] = nil
        }
        read.task?.cancel()
        read.finish()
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
            needsMeItems = WorkItemPolicy.sortByUpdatedAtDescending(updated)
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
        resolveIncomingDetail(item).resolved
    }

    private func resolveIncomingDetail(_ item: WorkItem) -> (resolved: WorkItem, supersededByLive: Bool) {
        if let live = detailsByID[item.id] {
            if WorkItemPolicy.isStrictlyNewer(live, than: item) {
                return (live, true)
            }
            if WorkItemPolicy.isStrictlyNewer(item, than: live) {
                // Strictly newer sparse list/WS update: keep only immutable execution metadata
                // (`model`, `effort`, `originSessionName`, `delegationDepth`), never stale report fields.
                let merged = item.preservingExecutionMetadata(from: live)
                detailsByID[item.id] = merged
                return (merged, false)
            }
            // Equal timestamp: preserve immutable execution metadata and matching-lifecycle report metadata.
            let merged = item.preservingLeadMetadata(from: live)
            detailsByID[item.id] = merged
            return (merged, false)
        }
        detailsByID[item.id] = item
        return (item, false)
    }

    private func rebuildAllItems() {
        let next = WorkItemPolicy.aggregate(
            workspaceItems: Array(itemsByWorkspace.values),
            needsMeItems: needsMeItems,
            ungroupedItems: Array(ungroupedItemsByID.values),
            latestByID: detailsByID
        )
        if next != allItems {
            let previous = cachedPresentations
            var updated: [String: (item: WorkItem, presentation: WorkItemPresentation)] = [:]
            updated.reserveCapacity(next.count)
            for item in next {
                if let cached = previous[item.id], cached.item == item {
                    updated[item.id] = cached
                } else {
                    updated[item.id] = (item, WorkItemPolicy.presentation(for: item))
                }
            }
            allItems = next
            cachedPresentations = updated
            allItemsRevision &+= 1
        }
    }

    private func updateWaitingAnswerKeys() {
        let next = Set(needsMeItems.compactMap { item -> String? in
            guard !WorkItemPolicy.isEnded(item), item.stage == "answer", let jid = item.workspaceJid, let sid = item.agentId else { return nil }
            return SessionAddress.runtimeJid(workspaceJid: jid, sessionId: sid)
        })
        if next != waitingAnswerKeys { waitingAnswerKeys = next }
    }
}
