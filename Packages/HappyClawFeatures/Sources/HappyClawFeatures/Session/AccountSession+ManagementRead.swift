import Foundation
import HappyClawKit

@MainActor
extension AccountSession {
    public var agentProfiles: [AgentProfile] { isClosed ? [] : agentDirectory.profiles }

    var canManageAgentProfiles: Bool {
        guard !isClosed, let user = store.currentUser else { return false }
        return user.role != "guest"
    }

    /// `force` 只跳过目录的 30 秒缓存时限；同一账号已有请求时，各窗口仍等待同一份结果，不再发第二次请求。
    func loadAgentProfiles(force: Bool = false) async {
        await agentDirectory.load(for: self, force: force)
    }

    func readAgentProfiles() async throws -> [AgentProfile] {
        try await withManagementClient { try await $0.fetchAgentProfiles() }
    }

    func readMonitorStatus() async throws -> MonitorSystemStatus {
        try await withManagementClient { try await $0.fetchMonitorStatus() }
    }

    func readUsageSummary() async throws -> UsageSummary {
        try await withManagementClient { try await $0.fetchUsageSummary() }
    }

    func readWorkspaceMemory(workspaceJid: String, query: String?, forceFresh: Bool = false) async throws -> [WorkspaceMemoryItem] {
        try await withManagementClient {
            if forceFresh {
                return try await $0.fetchMemoryItemsFresh(workspaceJid: workspaceJid, query: query)
            }
            return try await $0.fetchMemoryItems(workspaceJid: workspaceJid, query: query)
        }
    }

    func readWorkspaceMemoryDreamStatus(workspaceJid: String, forceFresh: Bool = false) async throws -> WorkspaceMemoryDreamStatus? {
        try await withManagementClient {
            try await $0.fetchWorkspaceMemoryDreamStatus(workspaceJid: workspaceJid, forceFresh: forceFresh)
        }
    }

    func readMemoryDetail(workspaceJid: String, itemId: String, forceFresh: Bool = false) async throws -> WorkspaceMemoryItem {
        try await withManagementClient { try await $0.fetchMemoryItem(workspaceJid: workspaceJid, itemId: itemId, forceFresh: forceFresh) }
    }

    func readMemoryVersions(workspaceJid: String, itemId: String, cursor: String?, forceFresh: Bool = false) async throws -> MemoryVersionPage {
        try await withManagementClient { try await $0.fetchMemoryVersions(workspaceJid: workspaceJid, itemId: itemId, cursor: cursor, forceFresh: forceFresh) }
    }

    /// 单次管理请求绑定发起时的客户端，取消、关闭账号或客户端替换后的旧结果一律丢弃。
    func withManagementClient<Value: Sendable>(
        _ fetch: @MainActor (HappyClawAPIClient) async throws -> Value
    ) async throws -> Value {
        guard taskScope.isActive, !isClosed, let client = apiClient else { throw CancellationError() }
        let result: Result<Value, any Error>
        do {
            result = .success(try await fetch(client))
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            result = .failure(error)
        }
        guard taskScope.isActive, !isClosed, apiClient === client else { throw CancellationError() }
        return try result.get()
    }
}
