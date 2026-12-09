import HappyClawKit

@MainActor
extension AccountSession {
    /// 单次只读请求绑定发起时的客户端。该方法不保存页面状态或触发其他页面刷新。
    func readUsageSummary() async throws -> UsageSummary {
        guard taskScope.isActive, !isClosed, let client = apiClient else { throw CancellationError() }
        let result: Result<UsageSummary, any Error>
        do {
            result = .success(try await client.fetchUsageSummary())
        } catch {
            result = .failure(error)
        }
        guard taskScope.isActive, !isClosed, apiClient === client else { throw CancellationError() }
        return try result.get()
    }
}
