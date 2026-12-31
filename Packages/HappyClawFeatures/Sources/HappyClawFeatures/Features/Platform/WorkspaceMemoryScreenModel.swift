import Foundation
import Observation
import HappyClawKit
import HappyClawSession

/// 每个窗口的记忆页独立加载，已切换的工作区或账号不能收到旧结果。
@MainActor
@Observable
final class WorkspaceMemoryScreenModel {
    struct Target: Equatable {
        let accountID: AccountSessionID
        let workspaceJid: String
        let userEpoch: UInt64

        @MainActor
        init?(account: AccountSession?, workspaceJid: String?) {
            guard let account, !account.isClosed, let workspaceJid else { return nil }
            self.accountID = account.id
            self.workspaceJid = workspaceJid
            self.userEpoch = account.store.sharedData.messageCacheUserEpoch
        }
    }

    private(set) var target: Target?
    private(set) var items: [WorkspaceMemoryItem] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var dreamStatus: WorkspaceMemoryDreamStatus?
    private(set) var isLoadingDreamStatus = false
    @ObservationIgnored private var requestID: UUID?
    @ObservationIgnored private var unavailable = false
    @ObservationIgnored private var dreamRequestID: UUID?
    @ObservationIgnored private var dreamUnavailable = false

    enum DreamActionKind { case updatingConfig, previewing, running, undoing }

    private(set) var activeDreamAction: DreamActionKind?
    var isMutatingDream: Bool { activeDreamAction != nil }
    private(set) var dreamActionNotice: String?
    private(set) var dreamActionError: String?
    private(set) var blockedRun: MemoryDreamRunRecord?
    var dryRunPreview: MemoryDreamRunResult?
    private weak var dreamAccount: AccountSession?
    private var writesDenied = false
    private var dreamStatusStaleAfterMutation = false
    private var serverConfirmedRunning = false
    @ObservationIgnored private var mutationID: UUID?

    var canWriteDream: Bool {
        guard !writesDenied, dreamStatus != nil, let target, let account = dreamAccount,
              Target(account: account, workspaceJid: target.workspaceJid) == target else { return false }
        return account.canManageWorkspaceMemoryDream(workspaceJid: target.workspaceJid)
    }

    var isDreamRunning: Bool {
        serverConfirmedRunning || dreamStatus?.effectiveStatus == .running
    }

    var latestUndoableRun: MemoryDreamRunRecord? {
        guard !dreamStatusStaleAfterMutation,
              !isDreamRunning,
              let latestChanged = dreamStatus?.runs.first(where: { $0.status == .changed }),
              latestChanged.undoState == .available else {
            return nil
        }
        return latestChanged
    }

    private func resetForTarget(_ nextTarget: Target?) {
        target = nextTarget
        mutationID = nil
        activeDreamAction = nil
        dreamAccount = nil
        writesDenied = false
        dreamStatusStaleAfterMutation = false
        serverConfirmedRunning = false
        dreamActionError = nil
        dreamActionNotice = nil
        dryRunPreview = nil
        blockedRun = nil
        requestID = nil
        items = []
        isLoading = false
        errorMessage = nil
        unavailable = false
        dreamRequestID = nil
        dreamStatus = nil
        isLoadingDreamStatus = false
        dreamUnavailable = false
    }

    func load(for account: AccountSession?, workspaceJid: String?, query: String? = nil, force: Bool = false, forceFresh: Bool = false) async {
        guard !Task.isCancelled else { return }
        let currentTarget = Target(account: account, workspaceJid: workspaceJid)
        if target != currentTarget {
            resetForTarget(currentTarget)
        }
        guard let account, let currentTarget, account.taskScope.isActive,
              force || (requestID == nil && !unavailable) else { return }

        let request = UUID()
        requestID = request
        isLoading = true
        errorMessage = nil
        defer {
            if requestID == request {
                isLoading = false
                requestID = nil
            }
        }
        do {
            let result = try await account.readWorkspaceMemory(
                workspaceJid: currentTarget.workspaceJid,
                query: query,
                forceFresh: forceFresh
            )
            guard !Task.isCancelled, requestID == request, target == currentTarget,
                  Target(account: account, workspaceJid: currentTarget.workspaceJid) == currentTarget,
                  account.taskScope.isActive else { return }
            var seen = Set<String>()
            items = result.filter { seen.insert($0.id).inserted }
            unavailable = false
        } catch is CancellationError {
            return
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            guard requestID == request, target == currentTarget,
                  Target(account: account, workspaceJid: currentTarget.workspaceJid) == currentTarget,
                  account.taskScope.isActive else { return }
            if let apiError = error as? HappyClawAPIError,
               apiError.knownCode?.isMissingRouteCode ?? (apiError.statusCode == 404 || apiError.statusCode == 405) {
                // 老服务端缺少列表端点时不反复探测；搜索端点缺失不影响列表。
                unavailable = query?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true
                return
            }
            errorMessage = "加载记忆失败：\(error.localizedDescription)"
        }
    }

    /// Loads read-only Auto Dream status independently from the memory item list so legacy servers,
    /// guest/non-owner 403/404, standby 503, or transient failures never block memory browsing.
    func loadDreamStatus(for account: AccountSession?, workspaceJid: String?, force: Bool = false) async {
        guard !Task.isCancelled else { return }
        let currentTarget = Target(account: account, workspaceJid: workspaceJid)
        if target != currentTarget {
            resetForTarget(currentTarget)
        }
        guard let account, let currentTarget, account.taskScope.isActive,
              force || (dreamRequestID == nil && !dreamUnavailable) else { return }

        let request = UUID()
        dreamRequestID = request
        isLoadingDreamStatus = true
        defer {
            if dreamRequestID == request {
                isLoadingDreamStatus = false
                dreamRequestID = nil
            }
        }
        do {
            // Screen model owns request deduplication via `dreamRequestID`; pass `forceFresh: true`
            // so workspace switches and view dismissals cancel the underlying transport immediately
            // and pull-to-refresh bypasses any stalled in-flight GET.
            let fetched = try await account.readWorkspaceMemoryDreamStatus(
                workspaceJid: currentTarget.workspaceJid,
                forceFresh: true
            )
            guard dreamRequestID == request, target == currentTarget,
                  Target(account: account, workspaceJid: currentTarget.workspaceJid) == currentTarget,
                  account.taskScope.isActive else { return }
            guard !Task.isCancelled else { return }
            dreamAccount = account
            dreamStatus = fetched
            dreamStatusStaleAfterMutation = false
            serverConfirmedRunning = false
            dreamUnavailable = (fetched == nil)
        } catch is CancellationError {
            return
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            guard dreamRequestID == request, target == currentTarget,
                  Target(account: account, workspaceJid: currentTarget.workspaceJid) == currentTarget,
                  account.taskScope.isActive else { return }
            // Non-blocking degradation: never overwrite `errorMessage` for the main memory list.
            if dreamStatus == nil {
                dreamUnavailable = false
            }
        }
    }

    func updateDreamConfig(for account: AccountSession?, workspaceJid: String?,
                           enabled: Bool? = nil, mode: MemoryDreamMode? = nil) async {
        let existingConfig = dreamStatus?.config ?? MemoryDreamConfig()
        await mutate(.updatingConfig, account, workspaceJid) { account, jid in
            .config(try await account.updateWorkspaceMemoryDreamConfig(
                workspaceJid: jid, enabled: enabled, mode: mode, merging: existingConfig
            ))
        }
    }

    func previewDream(for account: AccountSession?, workspaceJid: String?) async {
        await mutate(.previewing, account, workspaceJid) { account, jid in
            .run(try await account.runWorkspaceMemoryDream(workspaceJid: jid, dryRun: true))
        }
    }

    func runDreamNow(for account: AccountSession?, workspaceJid: String?, allowHighChurn: Bool = false) async {
        await mutate(.running, account, workspaceJid) { account, jid in
            .run(try await account.runWorkspaceMemoryDream(workspaceJid: jid, allowHighChurn: allowHighChurn))
        }
    }

    func undoDreamRun(runId: String, for account: AccountSession?, workspaceJid: String?) async {
        guard !Task.isCancelled, !isMutatingDream, canWriteDream, let account, account === dreamAccount,
              let jid = workspaceJid, let target, target == Target(account: account, workspaceJid: jid) else { return }
        guard let currentUndoable = latestUndoableRun, currentUndoable.id == runId else {
            dreamActionError = "该整理批次状态已变化，请刷新后再试"
            return
        }
        await mutate(.undoing, account, workspaceJid) { account, jid in
            .undo(try await account.undoWorkspaceMemoryDreamRun(workspaceJid: jid, runId: runId))
        }
    }

    private enum Response {
        case config(MemoryDreamConfig)
        case run(MemoryDreamRunResult)
        case undo(MemoryDreamUndoResult)
    }

    private func mutate(_ kind: DreamActionKind, _ account: AccountSession?, _ workspaceJid: String?,
                        perform: (AccountSession, String) async throws -> Response) async {
        guard !Task.isCancelled, !isMutatingDream, !isDreamRunning, canWriteDream, let account, account === dreamAccount,
              let jid = workspaceJid, let target, target == Target(account: account, workspaceJid: jid) else { return }
        let token = UUID()
        mutationID = token
        activeDreamAction = kind
        dreamActionNotice = nil
        dreamActionError = nil
        blockedRun = nil
        dryRunPreview = nil
        defer {
            if mutationID == token {
                activeDreamAction = nil
                mutationID = nil
            }
        }

        let startTarget = target
        func isSameMutationTarget() -> Bool {
            !Task.isCancelled && mutationID == token && account.taskScope.isActive
                && self.target == startTarget
                && Target(account: account, workspaceJid: jid) == startTarget
        }

        do {
            let response = try await perform(account, jid)
            guard isSameMutationTarget() else { return }
            switch response {
            case .config(let config):
                guard let status = dreamStatus else { return }
                // An earlier status request may still carry the pre-PATCH config.
                dreamRequestID = nil
                isLoadingDreamStatus = false
                dreamStatus = WorkspaceMemoryDreamStatus(workspaceJid: jid, config: config, state: status.state,
                                                         metrics: status.metrics, runs: status.runs)
                dreamActionNotice = "已更新自动整理设置"
                return
            case .undo(let result):
                dreamActionNotice = "已撤回整理，恢复 \(result.restoredCount) 条记忆"
            case .run(let result):
                let isRunningResult = result.state?.running == true
                    || result.state?.lastStatus == .running
                    || result.run?.status == .running
                if isRunningResult {
                    // Supersede any pre-mutation status GET so an older idle response cannot clear the running lock.
                    dreamRequestID = nil
                    isLoadingDreamStatus = false
                    serverConfirmedRunning = true
                }
                if result.skipped {
                    dreamActionNotice = result.skipReason.flatMap(MemoryAutoDreamBannerPresentation.localizedGateReason)
                        ?? "已跳过本次整理"
                    if isRunningResult {
                        await loadDreamStatus(for: account, workspaceJid: jid, force: true)
                    }
                    return
                }
                if let run = result.run, run.status == .blocked {
                    blockedRun = run
                    let reason = run.reason == "circuit_breaker" ? nil : run.reason
                    dreamActionError = "变动过大，已触发保护。\(reason ?? "请先预览并审阅变更。")"
                    await loadDreamStatus(for: account, workspaceJid: jid, force: true)
                    return
                }
                if result.run?.status == .failed {
                    dreamActionError = result.run?.reason ?? "整理失败，请稍后重试"
                    await loadDreamStatus(for: account, workspaceJid: jid, force: true)
                    return
                }
                if result.run?.status == .running {
                    serverConfirmedRunning = true
                    dreamActionNotice = result.run?.summary ?? "整理任务正在后台运行，请稍后刷新查看结果"
                    await loadDreamStatus(for: account, workspaceJid: jid, force: true)
                    return
                }
                if kind == .previewing {
                    guard let run = result.run else {
                        dreamActionError = "服务器返回了无效的预览结果，请稍后重试"
                        return
                    }
                    switch run.status {
                    case .dryRun, .noChange:
                        dryRunPreview = result
                        return
                    case .changed:
                        dreamActionError = "服务器未以预览模式执行，已直接应用整理，正在刷新记忆列表。"
                    default:
                        dreamActionError = "服务器返回了未知的预览结果，正在刷新状态。"
                    }
                } else {
                    guard let run = result.run else {
                        dreamActionError = "服务器返回了无效的整理结果，请稍后重试"
                        await loadDreamStatus(for: account, workspaceJid: jid, force: true)
                        return
                    }
                    switch run.status {
                    case .changed:
                        dreamActionNotice = run.summary ?? "已完成整理"
                    case .noChange:
                        dreamActionNotice = run.summary ?? "本次没有记忆变更"
                        await loadDreamStatus(for: account, workspaceJid: jid, force: true)
                        return
                    case .running:
                        serverConfirmedRunning = true
                        dreamActionNotice = run.summary ?? "整理任务正在后台运行，请稍后刷新查看结果"
                        await loadDreamStatus(for: account, workspaceJid: jid, force: true)
                        return
                    default:
                        dreamActionError = run.summary ?? "服务器返回了未确认的整理结果，正在刷新状态。"
                    }
                }
            }
            dreamStatusStaleAfterMutation = true
            await loadDreamStatus(for: account, workspaceJid: jid, force: true)
            guard isSameMutationTarget() else { return }
            await load(for: account, workspaceJid: jid, force: true, forceFresh: true)
        } catch is CancellationError {
            return
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            guard isSameMutationTarget() else { return }
            switch MemoryDreamActionError.from(error) {
            case .unsupportedOrForbidden(503):
                dreamActionError = "服务器处于待机状态，请稍后重试"
            case .unsupportedOrForbidden:
                writesDenied = true
                dreamActionNotice = "当前仅可查看自动整理状态"
            case .undoConflict:
                dreamStatusStaleAfterMutation = true
                dreamActionError = "部分记忆在整理后被手动编辑。为避免覆盖后续修改，已取消撤回。"
                await loadDreamStatus(for: account, workspaceJid: jid, force: true)
            case .undoExpired:
                dreamStatusStaleAfterMutation = true
                dreamActionError = "该批次已超过 45 天撤回期限"
                await loadDreamStatus(for: account, workspaceJid: jid, force: true)
            case .undoUnavailable:
                dreamStatusStaleAfterMutation = true
                dreamActionError = "该批次已无法撤回"
                await loadDreamStatus(for: account, workspaceJid: jid, force: true)
            case .alreadyRunning:
                dreamRequestID = nil
                isLoadingDreamStatus = false
                serverConfirmedRunning = true
                dreamActionError = "已有整理任务在运行，请稍后重试"
                await loadDreamStatus(for: account, workspaceJid: jid, force: true)
            case .modelUnavailable:
                dreamActionError = "整理模型不可用，请在 Web 中检查模型配置"
            case .serverError(let message):
                dreamActionError = "操作失败：\(message)"
            }
        }
    }
}
