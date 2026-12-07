import Foundation
import HappyClawKit

public enum HCImBindingTarget: Identifiable, Equatable, Sendable {
    case session(workspaceJid: String, sessionId: String, sessionName: String)
    case workspace(workspaceJid: String, workspaceName: String)

    public var id: String {
        switch self {
        case let .session(workspaceJid, sessionId, _):
            return "session:\(workspaceJid)#\(sessionId)"
        case let .workspace(workspaceJid, _):
            return "workspace:\(workspaceJid)"
        }
    }

    public var workspaceJid: String {
        switch self {
        case let .session(workspaceJid, _, _), let .workspace(workspaceJid, _):
            return workspaceJid
        }
    }
}

public extension AppStore {
    /// Any workspace JID owned by the user that can serve as anchor for user-scoped IM discovery/listing.
    var imAnchorWorkspaceJid: String? {
        if let selected = selectedWorkspaceJid, workspaces.contains(where: { $0.jid == selected }) {
            return selected
        }
        if let home = workspaces.first(where: { $0.isHome == true })?.jid {
            return home
        }
        return workspaces.first?.jid
    }

    /// Resolves which workspace owns a given session ID from loaded `sessionsByWorkspace`.
    func workspaceJid(forSessionId sessionId: String) -> String? {
        for (wsJid, sessions) in sessionsByWorkspace {
            if sessions.contains(where: { $0.id == sessionId }) {
                return wsJid
            }
        }
        return nil
    }

    // MARK: - Feishu One-Click App Registration

    func startFeishuAppRegistration(brand: FeishuBrand, name: String? = nil) async throws -> FeishuRegistration {
        let generation = loginGeneration
        if isDemoMode {
            let regId = "demo-feishu-reg-\(UUID().uuidString.prefix(8))"
            let expires = ISO8601DateFormatter().string(from: Date().addingTimeInterval(300))
            return FeishuRegistration(
                id: regId,
                status: .pending,
                brand: brand,
                userCode: "DEMO-\(Int.random(in: 1000...9999))",
                verificationUrl: "\(brand.consoleBaseURL)/feishu-demo-onboarding?code=\(regId)",
                qrDataUrl: nil,
                expiresAt: expires,
                interval: 2,
                error: nil,
                accountId: nil,
                eventConsoleUrl: nil
            )
        }
        guard let client = apiClient else { throw HappyClawAPIError.unauthorized }
        let registration = try await client.startFeishuAppRegistration(brand: brand, name: name)
        guard isCurrentGeneration(generation) else { throw CancellationError() }
        return registration
    }

    func pollFeishuAppRegistration(id: String, current: FeishuRegistration? = nil) async throws -> FeishuRegistrationPollResult {
        let generation = loginGeneration
        if isDemoMode {
            let accId = "ch-feishu-demo-\(UUID().uuidString.prefix(6))"
            let brand = current?.brand ?? .feishu
            let account = ChannelAccountItem(
                id: accId,
                provider: "feishu",
                name: "\(brand.shortName)机器人 · 扫码创建",
                status: "connected",
                enabled: true,
                pairedCount: 0,
                authMode: "credentials",
                authStatus: "authorized",
                transportStatus: "connected",
                hasCredentials: true,
                domain: brand.rawValue
            )
            if !channelAccounts.contains(where: { $0.id == accId }) {
                channelAccounts.insert(account, at: 0)
            }
            let finished = FeishuRegistration(
                id: id,
                status: .success,
                brand: brand,
                accountId: accId,
                eventConsoleUrl: "\(brand.consoleBaseURL)/cli_demo/event"
            )
            let merged = current?.mergingPolled(finished) ?? finished
            return FeishuRegistrationPollResult(registration: merged, account: account)
        }
        guard let client = apiClient else { throw HappyClawAPIError.unauthorized }
        let result = try await client.pollFeishuAppRegistration(id: id)
        guard isCurrentGeneration(generation) else { throw CancellationError() }
        if result.registration.status == .success {
            if let account = result.account {
                upsertChannelAccount(account)
            }
            await loadCapabilitiesIfNeeded(force: true)
        }
        let merged = current?.mergingPolled(result.registration) ?? result.registration
        return FeishuRegistrationPollResult(registration: merged, account: result.account)
    }

    func cancelFeishuAppRegistration(id: String) async {
        guard !isDemoMode, let client = apiClient else { return }
        // Best-effort cleanup when dismissing or regenerating QR: the backend may return
        // 409 (`registration_completing`) if the user already confirmed scan, or 404 if expired.
        do {
            try await client.cancelFeishuAppRegistration(id: id)
        } catch {
            #if DEBUG
            print("[FeishuRegistration] best-effort cancel \(id) ignored: \(error.localizedDescription)")
            #endif
        }
    }

    // MARK: - Channel Account Detail & Partial Update

    func refreshChannelAccountDetail(id: String) async throws -> ChannelAccountItem {
        let generation = loginGeneration
        if isDemoMode {
            if let existing = channelAccounts.first(where: { $0.id == id }) {
                return existing
            }
            throw HappyClawAPIError.serverError(status: 404, message: "渠道账号不存在", code: nil)
        }
        guard let client = apiClient else { throw HappyClawAPIError.unauthorized }
        let updated = try await client.fetchChannelAccountDetail(id: id)
        guard isCurrentGeneration(generation) else { throw CancellationError() }
        upsertChannelAccount(updated)
        return updated
    }

    @discardableResult
    func updateChannelAccount(id: String, patch: ChannelAccountPatch) async throws -> ChannelAccountItem {
        let generation = loginGeneration
        if isDemoMode {
            guard let idx = channelAccounts.firstIndex(where: { $0.id == id }) else {
                throw HappyClawAPIError.serverError(status: 404, message: "渠道账号不存在", code: nil)
            }
            let old = channelAccounts[idx]
            let newWorkspace: String?
            switch patch.defaultWorkspaceJid {
            case .unchanged: newWorkspace = old.defaultWorkspaceJid
            case .clear: newWorkspace = nil
            case let .set(value): newWorkspace = value.isEmpty ? nil : value
            }
            let updated = ChannelAccountItem(
                id: old.id,
                provider: old.provider,
                name: patch.name ?? old.name,
                status: (patch.enabled ?? old.enabled) ? old.status : "disconnected",
                enabled: patch.enabled ?? old.enabled,
                pairedCount: old.pairedCount,
                authMode: old.authMode,
                authStatus: old.authStatus,
                transportStatus: (patch.enabled ?? old.enabled) ? (old.transportStatus ?? old.status) : "disconnected",
                isDefault: patch.isDefault ?? old.isDefault,
                defaultWorkspaceJid: newWorkspace,
                hasCredentials: old.hasCredentials ?? true,
                isLegacyDefault: old.isLegacyDefault,
                lastError: old.lastError,
                connectedAt: old.connectedAt,
                domain: patch.credentials?["domain"] ?? old.domain,
                streamingMode: patch.credentials?["streamingMode"] ?? old.streamingMode,
                bypassProxy: patch.credentials?["bypassProxy"].map { $0 != "false" } ?? old.bypassProxy,
                phoneNumber: old.phoneNumber
            )
            channelAccounts[idx] = updated
            showToast("已保存渠道配置")
            return updated
        }
        guard let client = apiClient else { throw HappyClawAPIError.unauthorized }
        let updated = try await client.updateChannelAccount(id: id, patch: patch)
        guard isCurrentGeneration(generation) else { throw CancellationError() }
        upsertChannelAccount(updated)
        await loadCapabilitiesIfNeeded(force: true)
        guard isCurrentGeneration(generation) else { return updated }
        showToast("已保存渠道配置")
        return updated
    }

    func upsertChannelAccount(_ account: ChannelAccountItem) {
        if let idx = channelAccounts.firstIndex(where: { $0.id == account.id }) {
            channelAccounts[idx] = account
        } else {
            channelAccounts.insert(account, at: 0)
        }
    }

    // MARK: - IM Groups Discovery & Bindings

    func refreshImGroups(workspaceJid: String? = nil) async {
        let generation = loginGeneration
        if isDemoMode { return }
        guard let client = apiClient else { return }
        let anchor = workspaceJid ?? imAnchorWorkspaceJid
        guard let anchor else { return }
        isLoadingImGroups = true
        defer { if isCurrentGeneration(generation) { isLoadingImGroups = false } }
        do {
            let fetched = try await client.fetchImGroups(workspaceJid: anchor)
            guard isCurrentGeneration(generation) else { return }
            imGroups = fetched
            domainErrors["im_bindings"] = nil
        } catch {
            guard isCurrentGeneration(generation) else { return }
            domainErrors["im_bindings"] = error.localizedDescription
        }
    }

    @discardableResult
    func syncImGroups(workspaceJid: String? = nil) async throws -> ImGroupSyncResult {
        let generation = loginGeneration
        if isDemoMode {
            showToast("已同步 IM 群组与会话")
            return ImGroupSyncResult(success: true, discovered: imGroups.count, updated: 0)
        }
        guard let client = apiClient else { throw HappyClawAPIError.unauthorized }
        guard let anchor = workspaceJid ?? imAnchorWorkspaceJid else {
            throw HappyClawAPIError.serverError(status: 400, message: "暂无可用工作区，请先创建或进入一个工作区", code: nil)
        }
        isSyncingImGroups = true
        defer { if isCurrentGeneration(generation) { isSyncingImGroups = false } }
        let result = try await client.syncImGroups(workspaceJid: anchor)
        guard isCurrentGeneration(generation) else { throw CancellationError() }
        await refreshImGroups(workspaceJid: anchor)
        guard isCurrentGeneration(generation) else { return result }
        if let discovered = result.discovered, discovered > 0 {
            showToast("同步完成，发现 \(discovered) 个聊天")
        } else {
            showToast("已同步最新聊天列表")
        }
        return result
    }

    func bindSessionImGroup(
        workspaceJid: String,
        sessionId: String,
        imJid: String,
        force: Bool = false,
        activationMode: ImActivationMode? = nil,
        audienceMode: ImAudienceMode? = nil
    ) async throws {
        let generation = loginGeneration
        if isDemoMode {
            applyDemoSessionBind(
                workspaceJid: workspaceJid,
                sessionId: sessionId,
                imJid: imJid,
                activationMode: activationMode,
                audienceMode: audienceMode
            )
            showToast("已绑定到当前会话")
            return
        }
        guard let client = apiClient else { throw HappyClawAPIError.unauthorized }
        try await client.bindSessionImGroup(
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            imJid: imJid,
            force: force,
            activationMode: activationMode,
            audienceMode: audienceMode
        )
        guard isCurrentGeneration(generation) else { return }
        await refreshImGroups(workspaceJid: workspaceJid)
        await refreshSessions(workspaceJid: workspaceJid)
        guard isCurrentGeneration(generation) else { return }
        showToast("已绑定到会话")
    }

    func unbindSessionImGroup(workspaceJid: String, sessionId: String, imJid: String) async throws {
        let generation = loginGeneration
        if isDemoMode {
            applyDemoUnbind(imJid: imJid)
            showToast("已解绑")
            return
        }
        guard let client = apiClient else { throw HappyClawAPIError.unauthorized }
        try await client.unbindSessionImGroup(workspaceJid: workspaceJid, sessionId: sessionId, imJid: imJid)
        guard isCurrentGeneration(generation) else { return }
        await refreshImGroups(workspaceJid: workspaceJid)
        await refreshSessions(workspaceJid: workspaceJid)
        guard isCurrentGeneration(generation) else { return }
        showToast("已解除绑定")
    }

    func bindWorkspaceImGroup(
        workspaceJid: String,
        imJid: String,
        force: Bool = false,
        activationMode: ImActivationMode? = nil,
        audienceMode: ImAudienceMode? = nil,
        ownerImId: String? = nil
    ) async throws {
        let generation = loginGeneration
        if isDemoMode {
            applyDemoWorkspaceBind(
                workspaceJid: workspaceJid,
                imJid: imJid,
                activationMode: activationMode,
                audienceMode: audienceMode
            )
            showToast("已绑定话题群到工作区")
            return
        }
        guard let client = apiClient else { throw HappyClawAPIError.unauthorized }
        try await client.bindWorkspaceImGroup(
            workspaceJid: workspaceJid,
            imJid: imJid,
            force: force,
            activationMode: activationMode,
            audienceMode: audienceMode,
            ownerImId: ownerImId
        )
        guard isCurrentGeneration(generation) else { return }
        await refreshImGroups(workspaceJid: workspaceJid)
        guard isCurrentGeneration(generation) else { return }
        showToast("已绑定话题群到工作区")
    }

    func unbindWorkspaceImGroup(workspaceJid: String, imJid: String) async throws {
        let generation = loginGeneration
        if isDemoMode {
            applyDemoUnbind(imJid: imJid)
            showToast("已解绑话题群")
            return
        }
        guard let client = apiClient else { throw HappyClawAPIError.unauthorized }
        try await client.unbindWorkspaceImGroup(workspaceJid: workspaceJid, imJid: imJid)
        guard isCurrentGeneration(generation) else { return }
        await refreshImGroups(workspaceJid: workspaceJid)
        guard isCurrentGeneration(generation) else { return }
        showToast("已解除话题群绑定")
    }

    func updateGlobalImBinding(
        imJid: String,
        targetMainJid: String? = nil,
        targetSessionId: String? = nil,
        unbind: Bool = false,
        force: Bool = false,
        activationMode: ImActivationMode? = nil,
        audienceMode: ImAudienceMode? = nil,
        ownerImId: OptionalPatchValue<String> = .unchanged
    ) async throws {
        let generation = loginGeneration
        if isDemoMode {
            if unbind {
                applyDemoUnbind(imJid: imJid)
                showToast("已解绑")
            } else if let sid = targetSessionId, !sid.isEmpty {
                let wsJid = targetMainJid ?? workspaceJid(forSessionId: sid) ?? imAnchorWorkspaceJid ?? "web:home"
                applyDemoSessionBind(
                    workspaceJid: wsJid,
                    sessionId: sid,
                    imJid: imJid,
                    activationMode: activationMode,
                    audienceMode: audienceMode
                )
                showToast("已更新绑定")
            } else if let wsJid = targetMainJid, !wsJid.isEmpty {
                applyDemoWorkspaceBind(
                    workspaceJid: wsJid,
                    imJid: imJid,
                    activationMode: activationMode,
                    audienceMode: audienceMode
                )
                showToast("已更新工作区绑定")
            } else {
                applyDemoPolicyUpdate(imJid: imJid, activationMode: activationMode, audienceMode: audienceMode)
                showToast("已更新响应策略")
            }
            return
        }
        guard let client = apiClient else { throw HappyClawAPIError.unauthorized }
        let previousWsJid = imGroups.first(where: { $0.jid == imJid })?.effectiveBoundWorkspaceJid
        try await client.updateGlobalImBinding(
            imJid: imJid,
            targetMainJid: targetMainJid,
            targetSessionId: targetSessionId,
            unbind: unbind,
            force: force,
            activationMode: activationMode,
            audienceMode: audienceMode,
            ownerImId: ownerImId
        )
        guard isCurrentGeneration(generation) else { return }
        await refreshImGroups()
        var workspacesToRefresh = Set<String>()
        if let targetMainJid, !targetMainJid.isEmpty { workspacesToRefresh.insert(targetMainJid) }
        if let previousWsJid, !previousWsJid.isEmpty { workspacesToRefresh.insert(previousWsJid) }
        if let selected = selectedWorkspaceJid { workspacesToRefresh.insert(selected) }
        await withTaskGroup(of: Void.self) { group in
            for wsJid in workspacesToRefresh {
                group.addTask { [weak self] in
                    await self?.refreshSessions(workspaceJid: wsJid)
                }
            }
        }
        guard isCurrentGeneration(generation) else { return }
        showToast(unbind ? "已解除绑定" : "已保存绑定设置")
    }

    func resetImSenderAllowlist(imJid: String) async throws {
        let generation = loginGeneration
        if isDemoMode {
            if let idx = imGroups.firstIndex(where: { $0.jid == imJid }) {
                let old = imGroups[idx]
                imGroups[idx] = AvailableImGroup(
                    jid: old.jid,
                    name: old.name,
                    channelType: old.channelType,
                    conversationKind: old.conversationKind,
                    chatMode: old.chatMode,
                    groupMessageType: old.groupMessageType,
                    isThreadCapable: old.isThreadCapable,
                    accountId: old.accountId,
                    accountName: old.accountName,
                    boundAgentId: old.boundAgentId,
                    boundSessionId: old.boundSessionId,
                    boundMainJid: old.boundMainJid,
                    boundWorkspaceJid: old.boundWorkspaceJid,
                    boundTargetName: old.boundTargetName,
                    boundWorkspaceName: old.boundWorkspaceName,
                    bindingMode: old.bindingMode,
                    routingMode: old.routingMode,
                    replyPolicy: old.replyPolicy,
                    activationMode: old.activationMode,
                    audienceMode: old.audienceMode,
                    ownerImId: old.ownerImId,
                    senderAllowlistLocked: false,
                    memberCount: old.memberCount,
                    addedAt: old.addedAt
                )
            }
            showToast("已解除历史发送者限制")
            return
        }
        guard let client = apiClient else { throw HappyClawAPIError.unauthorized }
        try await client.resetImSenderAllowlist(imJid: imJid)
        guard isCurrentGeneration(generation) else { return }
        await refreshImGroups()
        guard isCurrentGeneration(generation) else { return }
        showToast("已解除历史发送者限制")
    }

    func deleteImGroupRecord(imJid: String) async throws {
        let generation = loginGeneration
        if isDemoMode {
            applyDemoUnbind(imJid: imJid)
            imGroups.removeAll { $0.jid == imJid }
            showToast("已删除失效聊天记录")
            return
        }
        guard let client = apiClient else { throw HappyClawAPIError.unauthorized }
        let previousWsJid = imGroups.first(where: { $0.jid == imJid })?.effectiveBoundWorkspaceJid
        try await client.deleteImGroupRecord(imJid: imJid)
        guard isCurrentGeneration(generation) else { return }
        imGroups.removeAll { $0.jid == imJid }
        if let previousWsJid {
            await refreshSessions(workspaceJid: previousWsJid)
        }
        guard isCurrentGeneration(generation) else { return }
        showToast("已删除聊天记录")
    }

    // MARK: - Team Mode (Feishu Ordinary Groups)

    func fetchTeamMounts(workspaceJid: String) async throws -> [TeamMountView] {
        let generation = loginGeneration
        if isDemoMode {
            return teamMountsByWorkspace[workspaceJid] ?? []
        }
        guard let client = apiClient else { throw HappyClawAPIError.unauthorized }
        let mounts = try await client.fetchTeamMounts(workspaceJid: workspaceJid)
        guard isCurrentGeneration(generation) else { throw CancellationError() }
        teamMountsByWorkspace[workspaceJid] = mounts
        return mounts
    }

    @discardableResult
    func saveTeamMountSettings(
        workspaceJid: String,
        channelJid: String,
        settings: TeamSettings
    ) async throws -> TeamMountView {
        if let problem = settings.validationProblem {
            throw HappyClawAPIError.decodingError(problem)
        }
        let generation = loginGeneration
        if isDemoMode {
            var list = teamMountsByWorkspace[workspaceJid] ?? []
            let existing = list.first(where: { $0.channelJid == channelJid })
            let updated = TeamMountView(
                channelJid: channelJid,
                channelName: existing?.channelName ?? imGroups.first(where: { $0.jid == channelJid })?.name,
                eligible: true,
                ineligibleReason: nil,
                settings: settings,
                routerAgentId: existing?.routerAgentId
            )
            if let idx = list.firstIndex(where: { $0.channelJid == channelJid }) {
                list[idx] = updated
            } else {
                list.append(updated)
            }
            teamMountsByWorkspace[workspaceJid] = list
            showToast("已保存团队模式配置")
            return updated
        }
        guard let client = apiClient else { throw HappyClawAPIError.unauthorized }
        let updated = try await client.saveTeamMountSettings(
            workspaceJid: workspaceJid,
            channelJid: channelJid,
            settings: settings
        )
        guard isCurrentGeneration(generation) else { throw CancellationError() }
        var list = teamMountsByWorkspace[workspaceJid] ?? []
        if let idx = list.firstIndex(where: { $0.channelJid == channelJid }) {
            list[idx] = updated
        } else {
            list.append(updated)
        }
        teamMountsByWorkspace[workspaceJid] = list
        showToast("已保存团队模式配置")
        return updated
    }

    // MARK: - Demo Mutation Helpers

    private func applyDemoSessionBind(
        workspaceJid: String,
        sessionId: String,
        imJid: String,
        activationMode: ImActivationMode?,
        audienceMode: ImAudienceMode?
    ) {
        let wsName = workspaces.first(where: { $0.jid == workspaceJid })?.name
        let sessionName = sessionsByWorkspace[workspaceJid]?.first(where: { $0.id == sessionId })?.name
        var groupName = imJid
        if let idx = imGroups.firstIndex(where: { $0.jid == imJid }) {
            let old = imGroups[idx]
            groupName = old.name
            imGroups[idx] = AvailableImGroup(
                jid: old.jid,
                name: old.name,
                channelType: old.channelType,
                conversationKind: old.conversationKind,
                chatMode: old.chatMode,
                groupMessageType: old.groupMessageType,
                isThreadCapable: old.isThreadCapable,
                accountId: old.accountId,
                accountName: old.accountName,
                boundAgentId: sessionId,
                boundSessionId: sessionId,
                boundMainJid: workspaceJid,
                boundWorkspaceJid: workspaceJid,
                boundTargetName: sessionName ?? old.boundTargetName,
                boundWorkspaceName: wsName ?? old.boundWorkspaceName,
                bindingMode: "single_context",
                routingMode: "single_session",
                replyPolicy: "source_only",
                activationMode: activationMode?.rawValue ?? old.activationMode,
                audienceMode: audienceMode?.rawValue ?? old.audienceMode,
                ownerImId: old.ownerImId,
                senderAllowlistLocked: old.senderAllowlistLocked,
                memberCount: old.memberCount,
                addedAt: old.addedAt
            )
        }
        syncDemoSessionLinkedGroups(imJid: imJid, groupName: groupName, targetWorkspaceJid: workspaceJid, targetSessionId: sessionId)
    }

    private func applyDemoWorkspaceBind(
        workspaceJid: String,
        imJid: String,
        activationMode: ImActivationMode?,
        audienceMode: ImAudienceMode?
    ) {
        let wsName = workspaces.first(where: { $0.jid == workspaceJid })?.name
        if let idx = imGroups.firstIndex(where: { $0.jid == imJid }) {
            let old = imGroups[idx]
            imGroups[idx] = AvailableImGroup(
                jid: old.jid,
                name: old.name,
                channelType: old.channelType,
                conversationKind: old.conversationKind,
                chatMode: old.chatMode,
                groupMessageType: old.groupMessageType,
                isThreadCapable: old.isThreadCapable,
                accountId: old.accountId,
                accountName: old.accountName,
                boundAgentId: nil,
                boundSessionId: nil,
                boundMainJid: workspaceJid,
                boundWorkspaceJid: workspaceJid,
                boundTargetName: nil,
                boundWorkspaceName: wsName ?? old.boundWorkspaceName,
                bindingMode: "thread_map",
                routingMode: "thread_map",
                replyPolicy: "source_only",
                activationMode: activationMode?.rawValue ?? old.activationMode,
                audienceMode: audienceMode?.rawValue ?? old.audienceMode,
                ownerImId: old.ownerImId,
                senderAllowlistLocked: old.senderAllowlistLocked,
                memberCount: old.memberCount,
                addedAt: old.addedAt
            )
        }
        syncDemoSessionLinkedGroups(imJid: imJid, groupName: "", targetWorkspaceJid: nil, targetSessionId: nil)
    }

    private func applyDemoPolicyUpdate(
        imJid: String,
        activationMode: ImActivationMode?,
        audienceMode: ImAudienceMode?
    ) {
        guard let idx = imGroups.firstIndex(where: { $0.jid == imJid }) else { return }
        let old = imGroups[idx]
        imGroups[idx] = AvailableImGroup(
            jid: old.jid,
            name: old.name,
            channelType: old.channelType,
            conversationKind: old.conversationKind,
            chatMode: old.chatMode,
            groupMessageType: old.groupMessageType,
            isThreadCapable: old.isThreadCapable,
            accountId: old.accountId,
            accountName: old.accountName,
            boundAgentId: old.boundAgentId,
            boundSessionId: old.boundSessionId,
            boundMainJid: old.boundMainJid,
            boundWorkspaceJid: old.boundWorkspaceJid,
            boundTargetName: old.boundTargetName,
            boundWorkspaceName: old.boundWorkspaceName,
            bindingMode: old.bindingMode,
            routingMode: old.routingMode,
            replyPolicy: old.replyPolicy,
            activationMode: activationMode?.rawValue ?? old.activationMode,
            audienceMode: audienceMode?.rawValue ?? old.audienceMode,
            ownerImId: old.ownerImId,
            senderAllowlistLocked: old.senderAllowlistLocked,
            memberCount: old.memberCount,
            addedAt: old.addedAt
        )
    }

    private func applyDemoUnbind(imJid: String) {
        if let idx = imGroups.firstIndex(where: { $0.jid == imJid }) {
            let old = imGroups[idx]
            imGroups[idx] = AvailableImGroup(
                jid: old.jid,
                name: old.name,
                channelType: old.channelType,
                conversationKind: old.conversationKind,
                chatMode: old.chatMode,
                groupMessageType: old.groupMessageType,
                isThreadCapable: old.isThreadCapable,
                accountId: old.accountId,
                accountName: old.accountName,
                boundAgentId: nil,
                boundSessionId: nil,
                boundMainJid: nil,
                boundWorkspaceJid: nil,
                boundTargetName: nil,
                boundWorkspaceName: nil,
                bindingMode: nil,
                routingMode: nil,
                replyPolicy: old.replyPolicy,
                activationMode: old.activationMode,
                audienceMode: old.audienceMode,
                ownerImId: old.ownerImId,
                senderAllowlistLocked: old.senderAllowlistLocked,
                memberCount: old.memberCount,
                addedAt: old.addedAt
            )
        }
        syncDemoSessionLinkedGroups(imJid: imJid, groupName: "", targetWorkspaceJid: nil, targetSessionId: nil)
    }

    private func syncDemoSessionLinkedGroups(
        imJid: String,
        groupName: String,
        targetWorkspaceJid: String?,
        targetSessionId: String?
    ) {
        for wsJid in Array(sessionsByWorkspace.keys) {
            guard var list = sessionsByWorkspace[wsJid] else { continue }
            var changed = false
            for idx in list.indices {
                var linked = list[idx].linkedImGroups ?? []
                let had = linked.contains(where: { $0.jid == imJid })
                if wsJid == targetWorkspaceJid && list[idx].id == targetSessionId {
                    if !had {
                        linked.append(LinkedImGroup(jid: imJid, name: groupName))
                        list[idx] = list[idx].withLinkedImGroups(linked)
                        changed = true
                    }
                } else if had {
                    linked.removeAll { $0.jid == imJid }
                    list[idx] = list[idx].withLinkedImGroups(linked.isEmpty ? nil : linked)
                    changed = true
                }
            }
            if changed {
                sessionsByWorkspace[wsJid] = list
            }
        }
    }
}
