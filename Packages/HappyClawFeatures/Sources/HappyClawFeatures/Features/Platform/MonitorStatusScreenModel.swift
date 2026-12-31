import Foundation
import Observation
import HappyClawKit
import HappyClawSession

/// 监控页打开时才读取状态；视图卸载、切账号或更新请求都会使旧结果失效。
@MainActor
@Observable
final class MonitorStatusScreenModel {
    private(set) var accountID: AccountSessionID?
    private(set) var status: MonitorSystemStatus?
    private(set) var errorMessage: String?
    private(set) var isLoading = false
    @ObservationIgnored private var requestID: UUID?
    private(set) var isUnavailable = false

    func load(for account: AccountSession?, force: Bool = false) async {
        guard !Task.isCancelled else { return }
        if accountID != account?.id {
            accountID = account?.id
            requestID = nil
            status = nil
            errorMessage = nil
            isLoading = false
            isUnavailable = false
        }
        guard let account, account.taskScope.isActive, !account.isClosed else { return }
        guard force || (requestID == nil && status == nil && !isUnavailable) else { return }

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
            let result = try await account.readMonitorStatus()
            guard !Task.isCancelled, requestID == request, account.taskScope.isActive, !account.isClosed else { return }
            status = result
            isUnavailable = false
        } catch is CancellationError {
            return
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            guard requestID == request, account.taskScope.isActive, !account.isClosed else { return }
            if let apiError = error as? HappyClawAPIError,
               apiError.knownCode?.isMissingRouteCode == true ||
               apiError.statusCode == 403 || apiError.statusCode == 404 || apiError.statusCode == 405 {
                isUnavailable = true
                status = nil
            } else {
                errorMessage = "加载服务器状态失败：\(error.localizedDescription)"
            }
        }
    }
}
