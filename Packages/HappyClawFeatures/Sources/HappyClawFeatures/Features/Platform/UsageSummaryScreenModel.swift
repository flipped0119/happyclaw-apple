import Foundation
import Observation
import HappyClawKit
import HappyClawSession

/// 用量页打开时才读取摘要；视图卸载、切账号或更新请求都会使旧结果失效。
@MainActor
@Observable
final class UsageSummaryScreenModel {
    private(set) var accountID: AccountSessionID?
    private(set) var summary: UsageSummary?
    private(set) var errorMessage: String?
    private(set) var isLoading = false
    @ObservationIgnored private var requestID: UUID?
    @ObservationIgnored private var unavailable = false

    func load(for account: AccountSession?, force: Bool = false) async {
        guard !Task.isCancelled else { return }
        if accountID != account?.id {
            accountID = account?.id
            requestID = nil
            summary = nil
            errorMessage = nil
            isLoading = false
            unavailable = false
        }
        guard let account, account.taskScope.isActive, !account.isClosed else { return }
        guard force || (requestID == nil && summary == nil && !unavailable) else { return }

        let request = UUID()
        requestID = request
        isLoading = true
        errorMessage = nil
        defer {
            if requestID == request {
                requestID = nil
                isLoading = false
            }
        }
        do {
            let result = try await account.readUsageSummary()
            guard !Task.isCancelled, requestID == request, account.taskScope.isActive, !account.isClosed else { return }
            summary = result
            unavailable = false
        } catch is CancellationError {
            return
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            guard requestID == request, account.taskScope.isActive, !account.isClosed else { return }
            if let apiError = error as? HappyClawAPIError,
               apiError.knownCode?.isMissingRouteCode ?? (apiError.statusCode == 404 || apiError.statusCode == 405) {
                // 与旧版兼容：没有用量端点时保留 Web 入口，不把不支持当作错误。
                unavailable = true
            } else {
                errorMessage = "加载用量失败：\(error.localizedDescription)"
            }
        }
    }
}
