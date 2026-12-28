import Foundation
import HappyClawCore
import Observation
import HappyClawKit
import HappyClawSession

/// 账号内所有窗口共用自动化列表与运行账本。页面只持有本地搜索、选中项与确认状态。
@MainActor
@Observable
public final class AutomationsStore {
    private enum ReadKey: Hashable { case overview, runs(String) }

    private struct Read {
        let token: UUID
        let task: Task<Void, Never>
    }

    private let runLimit = 50
    private let overviewTTL: TimeInterval = 30

    public private(set) var items: [AutomationItem] = []
    private(set) var runsByID: [String: [AutomationRunRecord]] = [:]
    private(set) var overviewError: String?
    private(set) var actionError: String?
    private(set) var runErrors: [String: String] = [:]
    private var actionToken: UUID?
    @ObservationIgnored private var actionTask: Task<Void, Never>?
    private var loading: Set<ReadKey> = []
    @ObservationIgnored private var reads: [ReadKey: Read] = [:]
    @ObservationIgnored private var lastOverviewRefresh: Date?
    @ObservationIgnored private var deletedIDs: Set<String> = []
    @ObservationIgnored private var runRevisions: [String: UInt64] = [:]

    var isActing: Bool { actionToken != nil }
    var isLoadingOverview: Bool { loading.contains(.overview) }
    func isLoadingRuns(id: String) -> Bool { loading.contains(.runs(id)) }

    func replaceItems(_ snapshot: [AutomationItem]) {
        var seen = Set<String>()
        items = snapshot.filter { !deletedIDs.contains($0.id) && seen.insert($0.id).inserted }
    }

    func seedRuns(_ snapshot: [String: [AutomationRunRecord]]) {
        runsByID = snapshot.filter { !deletedIDs.contains($0.key) }.mapValues { boundedRuns($0) }
    }

    func recordDeletion(id: String) {
        deletedIDs.insert(id)
        items.removeAll { $0.id == id }
        runsByID[id] = nil
        runRevisions[id] = nil
        reads.removeValue(forKey: .runs(id))?.task.cancel()
        loading.remove(.runs(id))
        runErrors[id] = nil
    }

    func runRevision(id: String) -> UInt64 { runRevisions[id, default: 0] }

    func recordRun(id: String, run: AutomationRunRecord) {
        guard !deletedIDs.contains(id) else { return }
        runRevisions[id, default: 0] &+= 1
        runsByID[id] = boundedRuns([run] + (runsByID[id] ?? []))
    }

    func applyFetchedRuns(_ fetched: [AutomationRunRecord], id: String, startedAt revision: UInt64) {
        guard items.contains(where: { $0.id == id }) else { return }
        // 请求期间若有实时事件或本地已读确认，以更新后的账本为先，REST 只补充缺失记录。
        let updated = runRevision(id: id) != revision ? (runsByID[id] ?? []) : []
        runsByID[id] = boundedRuns(updated + fetched)
    }

    func markRunsRead(id: String, runIDs: Set<String>, at timestamp: String) {
        guard !deletedIDs.contains(id), !runIDs.isEmpty, let current = runsByID[id] else { return }
        runRevisions[id, default: 0] &+= 1
        runsByID[id] = current.map { run in
            var value = run
            if runIDs.contains(run.id), value.readAt == nil { value.readAt = timestamp }
            return value
        }
    }

    func loadOverview(access: AutomationAccess, force: Bool = false, afterCurrent: Bool = false) async {
        guard access.isCurrent(), let client = access.client else { return }
        if !force, !afterCurrent, let lastOverviewRefresh,
           Date().timeIntervalSince(lastOverviewRefresh) < overviewTTL { return }
        await performRead(.overview, access: access, afterCurrent: afterCurrent) {
            do {
                let snapshot = try await client.fetchAutomations()
                guard access.isCurrent() else { return }
                self.replaceItems(snapshot)
                self.overviewError = nil
                self.lastOverviewRefresh = Date()
                access.saveItems(self.items)
            } catch {
                guard access.isCurrent(), !Self.isCancellation(error) else { return }
                if let apiError = error as? HappyClawAPIError,
                   apiError.knownCode?.isMissingRouteCode ?? (apiError.statusCode == 404 || apiError.statusCode == 405) {
                    self.lastOverviewRefresh = Date()
                    self.overviewError = nil
                } else {
                    self.lastOverviewRefresh = nil
                    self.overviewError = "加载自动化失败：\(error.localizedDescription)"
                }
            }
        }
    }

    func loadRuns(id: String, access: AutomationAccess, afterCurrent: Bool = false) async {
        guard access.isCurrent(), !deletedIDs.contains(id) else { return }
        guard let client = access.client else { runErrors[id] = "尚未连接服务器"; return }
        await performRead(.runs(id), access: access, afterCurrent: afterCurrent) {
            guard !self.deletedIDs.contains(id) else { return }
            let revision = self.runRevision(id: id)
            self.runErrors[id] = nil
            do {
                let fetched = try await client.fetchAutomationRuns(id: id)
                guard access.isCurrent() else { return }
                self.applyFetchedRuns(fetched, id: id, startedAt: revision)
            } catch {
                guard access.isCurrent(), !self.deletedIDs.contains(id), !Self.isCancellation(error) else { return }
                self.runErrors[id] = Self.message(for: error)
            }
        }
    }

    func toggle(_ item: AutomationItem, access: AutomationAccess) async {
        await performAction(access: access) { client, token in
            guard !self.deletedIDs.contains(item.id) else { return }
            let original = self.items.first { $0.id == item.id } ?? item
            let optimistic = Self.updatedStatus(for: original)
            if let index = self.items.firstIndex(where: { $0.id == item.id }) {
                self.items[index] = optimistic
            }
            do {
                if original.isActive { try await client.pauseAutomation(id: item.id) }
                else { try await client.resumeAutomation(id: item.id) }
            } catch {
                if self.actionToken == token, access.isAttached(), let index = self.items.firstIndex(of: optimistic) {
                    self.items[index] = original
                }
                throw error
            }
            guard self.actionToken == token, access.isCurrent(), !self.deletedIDs.contains(item.id) else { return }
            // 写入已确认；如果之后的列表刷新失败，保留已确认的启停，单独显示读取错误。
            access.saveItems(self.items)
            await self.loadOverview(access: access, force: true, afterCurrent: true)
            guard self.actionToken == token, access.isCurrent(), !self.deletedIDs.contains(item.id) else { return }
            access.showToast(original.isActive ? "已暂停自动化「\(original.name)」" : "已恢复自动化「\(original.name)」")
        }
    }

    func runNow(_ item: AutomationItem, access: AutomationAccess) async {
        await performAction(access: access) { client, token in
            guard !self.deletedIDs.contains(item.id) else { return }
            try await client.runAutomationNow(id: item.id)
            guard self.actionToken == token, access.isCurrent() else { return }
            await self.loadRuns(id: item.id, access: access, afterCurrent: true)
            guard self.actionToken == token, access.isCurrent(), !self.deletedIDs.contains(item.id) else { return }
            access.showToast("已立即触发「\(item.name)」")
        }
    }

    func cancelRun(id: String, runID: String, access: AutomationAccess) async {
        await performAction(access: access) { client, token in
            guard !self.deletedIDs.contains(id) else { return }
            try await client.cancelAutomationRun(id: id, runId: runID)
            guard self.actionToken == token, access.isCurrent() else { return }
            await self.loadRuns(id: id, access: access, afterCurrent: true)
        }
    }

    func markFailuresRead(id: String, runIDs: [String]? = nil, access: AutomationAccess) async {
        await performAction(access: access) { client, token in
            guard !self.deletedIDs.contains(id) else { return }
            let currentUnread = (self.runsByID[id] ?? []).filter { $0.isFailure && $0.readAt == nil }.map(\.id)
            let unread: [String]
            if let runIDs {
                let currentSet = Set(currentUnread)
                unread = runIDs.filter { currentSet.contains($0) }
            } else {
                unread = currentUnread
            }
            guard !unread.isEmpty else { return }
            try await client.markAutomationRunsRead(id: id, runIds: unread)
            guard self.actionToken == token, access.isCurrent() else { return }
            self.markRunsRead(id: id, runIDs: Set(unread), at: HCISO8601.plain.string(from: Date()))
            access.updateBadge()
        }
    }

    func reset() {
        for read in reads.values { read.task.cancel() }
        reads = [:]
        loading = []
        lastOverviewRefresh = nil
        overviewError = nil
        actionError = nil
        runErrors = [:]
        actionToken = nil
        actionTask?.cancel()
        actionTask = nil
        items = []
        runsByID = [:]
        deletedIDs = []
        runRevisions = [:]
    }

    private func performRead(
        _ key: ReadKey, access: AutomationAccess, afterCurrent: Bool,
        operation: @escaping @MainActor () async -> Void
    ) async {
        if let current = reads[key] {
            await current.task.value
            guard afterCurrent, access.isCurrent() else { return }
            if let next = reads[key] { await next.task.value; return }
        }
        guard access.isCurrent() else { return }
        let token = UUID()
        loading.insert(key)
        let task = access.scope.spawn { [weak self] in
            defer {
                if self?.reads[key]?.token == token {
                    self?.reads[key] = nil
                    self?.loading.remove(key)
                }
            }
            guard access.isCurrent() else { return }
            await operation()
        }
        reads[key] = Read(token: token, task: task)
        await task.value
    }

    private func performAction(
        access: AutomationAccess,
        operation: @escaping @MainActor (HappyClawAPIClient, UUID) async throws -> Void
    ) async {
        guard access.isCurrent(), actionToken == nil else { return }
        guard let client = access.client else { actionError = "尚未连接服务器"; return }
        let token = UUID()
        actionToken = token
        actionError = nil
        defer {
            if actionToken == token {
                actionToken = nil
                actionTask = nil
            }
        }
        let task = access.scope.spawn { [weak self] in
            guard access.isCurrent(), self?.actionToken == token else { return }
            do {
                try await operation(client, token)
            } catch {
                guard access.isCurrent(), self?.actionToken == token, !Self.isCancellation(error) else { return }
                self?.actionError = Self.message(for: error)
            }
        }
        actionTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func isCancellation(_ error: any Error) -> Bool {
        error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    private static func message(for error: any Error) -> String {
        if let apiError = error as? HappyClawAPIError, apiError.knownCode == .conflict || apiError.statusCode == 409 {
            return "内容已被其他会话修改。请重新加载最新版本后再编辑。"
        }
        return error.localizedDescription
    }

    private static func updatedStatus(for item: AutomationItem) -> AutomationItem {
        var value = AutomationItem(id: item.id, name: item.name, prompt: item.prompt,
                                   status: item.isActive ? "paused" : "active", schedule: item.schedule,
                                   silentWhenIdle: item.silentWhenIdle, nextRunAt: item.isActive ? "已暂停" : "即将重新计算",
                                   lastRunAt: item.lastRunAt, lastRunStatus: item.lastRunStatus,
                                   workspaceJid: item.workspaceJid, revision: item.revision)
        value.sessionMode = item.sessionMode
        value.targetSessionJid = item.targetSessionJid
        value.execution = item.execution
        value.stopWhen = item.stopWhen
        value.endAt = item.endAt
        return value
    }

    private func boundedRuns(_ entries: [AutomationRunRecord]) -> [AutomationRunRecord] {
        var seen = Set<String>()
        var result: [AutomationRunRecord] = []
        for entry in entries where seen.insert(entry.id).inserted {
            result.append(entry)
            if result.count == runLimit { break }
        }
        return result
    }
}
