import Foundation
import HappyClawKit
import HappyClawCore

@MainActor
extension AppStore {
    public var canManageCapabilities: Bool { isDemoMode || (currentUser != nil && currentUser?.role != "guest") }
    public func canManageEnvironment(_ workspace: WorkspaceGroup) -> Bool {
        canManageCapabilities && workspace.readOnly != true && (isDemoMode || currentUser?.role == "admin" || currentUser?.permissions?.contains("manage_group_env") == true)
    }
    public func canManageMCP(_ item: ManagedMCP) -> Bool {
        canManageCapabilities && item.readonly != true && (item.source != "system" || currentUser?.role == "admin" || isDemoMode)
    }
    /// Also used by view-local reads: no response/error may cross an identity change.
    func managementValue<Value: Sendable>(key: String, operation: () async throws -> Value) async -> Value? {
        let generation = loginGeneration
        guard !workflowBusyKeys.contains(key) else { return nil }
        workflowBusyKeys.insert(key); domainErrors[key] = nil
        defer { if isCurrentGeneration(generation) { workflowBusyKeys.remove(key) } }
        do {
            let value = try await operation()
            guard isCurrentGeneration(generation) else { return nil }
            return value
        } catch {
            guard isCurrentGeneration(generation) else { return nil }
            domainErrors[key] = error.localizedDescription
            return nil
        }
    }
    @discardableResult
    func managementAction(key: String = "management", operation: (HappyClawAPIClient) async throws -> Void) async -> Bool {
        guard canManageCapabilities else { domainErrors[key] = "当前账号只有查看权限"; return false }
        guard !isDemoMode else { domainErrors[key] = "Demo 模式下此操作不可用，请连接服务器后重试"; return false }
        guard let client = apiClient else { domainErrors[key] = "尚未连接服务器"; return false }
        return await managementValue(key: key) { try await operation(client); return true } ?? false
    }
    @discardableResult
    public func saveAgent(_ draft: AgentProfileDraft, editing profile: AgentProfile? = nil) async -> Bool {
        guard canManageCapabilities else { domainErrors["agentEdit"] = "当前账号只有查看权限"; return false }
        if let error = draft.validationError { domainErrors["agentEdit"] = error; return false }
        if isDemoMode {
            var value = AgentProfile(id: profile?.id ?? UUID().uuidString, name: draft.name, avatarEmoji: draft.avatar_emoji, avatarColor: draft.avatar_color.isEmpty ? nil : draft.avatar_color,
                identityPrompt: draft.identity_prompt, soulPrompt: draft.soul_prompt, agentsPrompt: draft.agents_prompt,
                toolsPrompt: draft.tools_prompt, isBuiltIn: profile?.isBuiltIn ?? false, workspaceCount: profile?.workspaceCount ?? 0)
            value.modelConfigId = draft.model_config_id; value.model = draft.model; value.promptMode = draft.prompt_mode; value.runtimePolicy = draft.runtime_policy ?? profile?.runtimePolicy
            agentProfiles.removeAll { $0.id == value.id }; agentProfiles.insert(value, at: 0); domainErrors["agentEdit"] = nil
            return true
        }
        guard let client = apiClient, let value = await managementValue(key: "agentEdit", operation: {
            try await client.saveAgentProfile(draft, id: profile?.id)
        }) else { return false }
        agentProfiles.removeAll { $0.id == value.id }; agentProfiles.insert(value, at: 0)
        return true
    }
    public func duplicateAgent(_ profile: AgentProfile) async {
        guard canManageCapabilities, !profile.isBuiltIn else { domainErrors["agentEdit"] = "内置智能体不能复制"; return }
        if isDemoMode { var draft = AgentProfileDraft(profile: profile); draft.name += " 副本"; _ = await saveAgent(draft); return }
        guard let client = apiClient, let value = await managementValue(key: "agentEdit", operation: {
            try await client.duplicateAgentProfile(id: profile.id)
        }) else { return }
        agentProfiles.insert(value, at: 0)
    }
    public func deleteAgent(_ profile: AgentProfile) async -> Bool {
        guard !profile.isBuiltIn else { domainErrors["agentEdit"] = "内置智能体不能删除"; return false }
        if isDemoMode { agentProfiles.removeAll { $0.id == profile.id }; return true }
        let ok = await managementAction(key: "agentEdit") { try await $0.deleteAgentProfile(id: profile.id) }
        if ok { agentProfiles.removeAll { $0.id == profile.id } }
        return ok
    }
    public func changeAccountPassword(current: String, new: String) async -> Bool {
        guard !isDemoMode else { domainErrors["security"] = "Demo 不支持修改密码"; return false }
        guard let client = apiClient else { return false }
        let generation = loginGeneration
        guard let token = await managementValue(key: "security", operation: { try await client.changePassword(current: current, new: new) }), isCurrentGeneration(generation) else { return false }
        do {
            try keychain.save(ServerCredentials(serverURL: serverURLString, username: currentUser?.username ?? "", sessionToken: token), synchronizable: iCloudKeychainEnabled)
            guard isCurrentGeneration(generation) else { return false }
            mirrorExtensionCredentials()
            // The previous socket authenticated with the revoked token. Reconnect using the new token.
            await wsClient?.disconnect()
            guard isCurrentGeneration(generation) else { return false }
            if let url = URL(string: serverURLString), enableWebSocket { startWebSocket(baseURL: url, token: token) }
            showToast("密码已更新，其他登录设备已注销")
            return true
        } catch {
            domainErrors["security"] = "密码已更新，但保存新凭据失败，请重新登录：\(error.localizedDescription)"
            return false
        }
    }
}
