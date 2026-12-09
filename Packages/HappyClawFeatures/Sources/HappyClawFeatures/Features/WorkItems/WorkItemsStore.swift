import Foundation
import Observation
import os
import HappyClawKit
import HappyClawSession

/// 工作项队列和按工作区的委派快照由账号共享。窗口只持有选中工作区、会话和筛选条件。
@MainActor
@Observable
final class WorkItemsStore {
    private struct Read {
        let id: UUID
        let task: Task<Void, Never>
    }

    private static let logger = Logger(subsystem: "io.happyclaw", category: "work-items")

    private(set) var items: [WorkItem] = []
    private(set) var detailsByID: [String: WorkItem] = [:]
    private(set) var itemsByWorkspace: [String: [WorkItem]] = [:]
    enum RequestError: LocalizedError {
        case disconnected
        var errorDescription: String? { "尚未连接服务器" }
    }

    private(set) var workspaceErrors: [String: String] = [:]
    private(set) var detailErrors: [String: String] = [:]
    private(set) var busyItemIDs: Set<String> = []
    private(set) var waitingAnswerKeys: Set<String> = []

    @ObservationIgnored private var reads: [String: Read] = [:]
    @ObservationIgnored private(set) var trailingTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var lastLoadedAt: [String: Date] = [:]
    @ObservationIgnored var throttleInterval: TimeInterval = 1.5

    func applyOverview(_ snapshot: [WorkItem]) {
        items = keepNewestDetails(in: snapshot)
        updateWaitingAnswerKeys()
    }

    func merge(_ item: WorkItem) {
        let item = keepNewestDetail(item)
        items.removeAll { $0.id == item.id }
        items.insert(item, at: 0)
        if let jid = item.workspaceJid {
            var workspaceItems = itemsByWorkspace[jid] ?? []
            workspaceItems.removeAll { $0.id == item.id }
            workspaceItems.append(item)
            itemsByWorkspace[jid] = workspaceItems
        }
        updateWaitingAnswerKeys()
    }

    func reset() {
        for read in reads.values { read.task.cancel() }
        for trailing in trailingTasks.values { trailing.cancel() }
        reads = [:]
        trailingTasks = [:]
        lastLoadedAt = [:]
        items = []
        detailsByID = [:]
        itemsByWorkspace = [:]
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
        _ workspaceJid: String, force: Bool, scope: AccountTaskScope, client: HappyClawAPIClient?,
        canLoad: @escaping @MainActor () -> Bool,
        onUnauthorized: @escaping @MainActor () -> Void
    ) async {
        guard scope.isActive else { return }
        guard canLoad() else {
            reads.removeValue(forKey: workspaceJid)?.task.cancel()
            trailingTasks.removeValue(forKey: workspaceJid)?.cancel()
            workspaceErrors[workspaceJid] = nil
            return
        }
        guard let client else { return }
        if !force, let read = reads[workspaceJid] {
            await read.task.value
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
                        await self.loadWorkspace(workspaceJid, force: true, scope: scope, client: client,
                                                 canLoad: canLoad, onUnauthorized: onUnauthorized)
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
                self.itemsByWorkspace[workspaceJid] = self.keepNewestDetails(in: fetched)
                self.workspaceErrors[workspaceJid] = nil
                self.lastLoadedAt[workspaceJid] = Date()
            } catch is CancellationError {
                return
            } catch let error as URLError where error.code == .cancelled {
                return
            } catch HappyClawAPIError.unauthorized {
                guard scope.isActive, self.reads[workspaceJid]?.id == id, canLoad() else { return }
                onUnauthorized()
            } catch {
                guard scope.isActive, self.reads[workspaceJid]?.id == id, canLoad() else { return }
                Self.logger.error("工作区工作项加载失败：\(error.localizedDescription, privacy: .private)")
                self.workspaceErrors[workspaceJid] = "后台任务状态加载失败：\(error.localizedDescription)"
            }
        }
        reads[workspaceJid] = Read(id: id, task: task)
        await task.value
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
        if let live = detailsByID[item.id], (live.updatedAt ?? "") > (item.updatedAt ?? "") {
            return live
        }
        detailsByID[item.id] = item
        return item
    }

    private func updateWaitingAnswerKeys() {
        let next = Set(items.compactMap { item -> String? in
            guard !item.isEnded, item.stage == "answer", let jid = item.workspaceJid, let sid = item.agentId else { return nil }
            return SessionAddress.runtimeJid(workspaceJid: jid, sessionId: sid)
        })
        if next != waitingAnswerKeys { waitingAnswerKeys = next }
    }
}
