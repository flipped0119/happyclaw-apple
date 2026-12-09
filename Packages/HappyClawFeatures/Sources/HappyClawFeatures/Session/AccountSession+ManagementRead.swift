import HappyClawKit

@MainActor
extension AccountSession {
    public var agentProfiles: [AgentProfile] { isClosed ? [] : agentDirectory.profiles }

    var canManageAgentProfiles: Bool {
        guard !isClosed, let user = store.currentUser else { return false }
        return user.role != "guest"
    }

    func loadAgentProfiles(force: Bool = false) async {
        await agentDirectory.load(for: self, force: force)
    }

    func readAgentProfiles() async throws -> [AgentProfile] {
        try await readManagementData { try await $0.fetchAgentProfiles() }
    }

    func readUsageSummary() async throws -> UsageSummary {
        try await readManagementData { try await $0.fetchUsageSummary() }
    }

    /// 单次只读请求绑定发起时的客户端，对关闭账号或客户端替换后的旧结果一律丢弃。
    private func readManagementData<Value: Sendable>(
        _ fetch: @MainActor (HappyClawAPIClient) async throws -> Value
    ) async throws -> Value {
        guard taskScope.isActive, !isClosed, let client = apiClient else { throw CancellationError() }
        let result: Result<Value, any Error>
        do {
            result = .success(try await fetch(client))
        } catch {
            result = .failure(error)
        }
        guard taskScope.isActive, !isClosed, apiClient === client else { throw CancellationError() }
        return try result.get()
    }
}
