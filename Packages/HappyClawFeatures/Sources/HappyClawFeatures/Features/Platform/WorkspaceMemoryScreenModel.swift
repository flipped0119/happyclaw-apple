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
    @ObservationIgnored private var requestID: UUID?
    @ObservationIgnored private var unavailable = false

    func load(for account: AccountSession?, workspaceJid: String?, query: String? = nil, force: Bool = false) async {
        guard !Task.isCancelled else { return }
        let currentTarget = Target(account: account, workspaceJid: workspaceJid)
        if target != currentTarget {
            target = currentTarget
            requestID = nil
            items = []
            isLoading = false
            errorMessage = nil
            unavailable = false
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
}
