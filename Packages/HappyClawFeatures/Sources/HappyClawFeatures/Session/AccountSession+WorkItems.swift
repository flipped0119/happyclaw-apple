import HappyClawKit
import HappyClawSession

@MainActor
extension AccountSession {
    func loadWorkspaceWorkItems(workspaceJid: String, force: Bool = false) async {
        let client = apiClient
        await workItemsStore.loadWorkspace(workspaceJid, force: force, scope: taskScope, client: client,
            canLoad: { [weak self] in
                guard let self, !self.isClosed else { return false }
                return self.apiClient === client && self.store.currentUser?.role != "guest"
                    && self.store.workspaces.first(where: { $0.jid == workspaceJid })?.workMode == "multi"
            }, onUnauthorized: { [weak self] in
                _ = self?.store.closeAccountSession(reason: .expired, authError: "登录已失效，请重新登录。")
            })
    }

    func loadWorkItem(id: String) async {
        await requestWorkItem(id: id) { try await $0.fetchWorkItem(id: id) }
    }

    func actOnWorkItem(_ item: WorkItem, approve: Bool) async {
        guard taskScope.isActive, !isClosed else { return }
        let action = taskScope.spawn { [weak self] in
            await self?.requestWorkItem(id: item.id) { try await $0.actOnWorkItem(id: item.id, approve: approve) }
        }
        await action.value
    }

    private func requestWorkItem(id: String, _ fetch: @MainActor (HappyClawAPIClient) async throws -> WorkItem) async {
        await workItemsStore.requestItem(id: id, scope: taskScope) {
            guard apiClient != nil else { throw WorkItemsStore.RequestError.disconnected }
            return try await withManagementClient(fetch)
        }
    }
}
