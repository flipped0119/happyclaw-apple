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

        @MainActor
        init?(account: AccountSession?, workspaceJid: String?) {
            guard let account, !account.isClosed, let workspaceJid else { return nil }
            self.accountID = account.id
            self.workspaceJid = workspaceJid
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

    private func resetForTarget(_ nextTarget: Target?) {
        target = nextTarget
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

    func load(for account: AccountSession?, workspaceJid: String?, query: String? = nil, force: Bool = false) async {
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
            let result = try await account.readWorkspaceMemory(workspaceJid: currentTarget.workspaceJid, query: query)
            guard requestID == request, account.taskScope.isActive else { return }
            var seen = Set<String>()
            items = result.filter { seen.insert($0.id).inserted }
            unavailable = false
        } catch is CancellationError {
            return
        } catch {
            guard requestID == request, account.taskScope.isActive else { return }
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
            guard dreamRequestID == request, target == currentTarget, account.taskScope.isActive else { return }
            dreamStatus = fetched
            dreamUnavailable = (fetched == nil)
        } catch is CancellationError {
            return
        } catch {
            guard dreamRequestID == request, target == currentTarget, account.taskScope.isActive else { return }
            // Non-blocking degradation: never overwrite `errorMessage` for the main memory list.
            if dreamStatus == nil {
                dreamUnavailable = false
            }
        }
    }
}
