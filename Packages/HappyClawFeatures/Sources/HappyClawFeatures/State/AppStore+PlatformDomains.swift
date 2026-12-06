import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

@MainActor
extension AppStore {
    // MARK: - Platform Domains Sync

    /// Hub and detail pages share endpoint freshness and in-flight requests.
    public func loadPlatformOverviewIfNeeded() async {
        let generation = loginGeneration
        guard !isDemoMode, apiClient != nil else { return }
        async let capabilities: Void = loadCapabilitiesIfNeeded()
        async let workItems: Void = loadAutomationsAndWorkItemsIfNeeded()
        async let observability: Void = loadObservabilityIfNeeded()
        if let workspaceJid = selectedWorkspaceJid {
            await refreshCoalescer.run(key: "memory-\(workspaceJid)", ttl: 30) {
                await self.refreshMemory(workspaceJid: workspaceJid, query: nil, generation: generation)
            }
        }
        _ = await (capabilities, workItems, observability)
    }

    private static let domainNames = [
        "skills": "技能", "mcp": "MCP 服务", "plugins": "插件", "channels": "渠道",
        "usage": "用量", "monitor": "监控", "agents": "智能体", "automations": "自动化",
        "workItems": "工作项", "memory": "记忆",
    ]

    private func isUnsupportedDomain(_ error: any Error) -> Bool {
        if case let HappyClawAPIError.serverError(status, _, _) = error {
            return status == 404 || status == 405
        }
        return false
    }

    private func recordDomainError(_ error: any Error, key: String) {
        domainErrors[key] = isUnsupportedDomain(error) ? nil
            : "加载\(Self.domainNames[key] ?? "平台数据")失败：\(error.localizedDescription)"
    }

    /// Each endpoint owns its freshness and error; a successful sibling cannot hide a failure.
    private func refreshDomain<Value: Sendable>(
        _ key: String,
        ttl: TimeInterval,
        force: Bool,
        generation: UUID,
        fetch: @escaping @Sendable () async throws -> Value,
        apply: @escaping @MainActor (Value) -> Void
    ) async {
        guard isCurrentGeneration(generation) else { return }
        await refreshCoalescer.run(key: key, ttl: ttl, force: force) {
            guard self.isCurrentGeneration(generation) else { return false }
            do {
                let value = try await fetch()
                guard self.isCurrentGeneration(generation) else { return false }
                apply(value)
                self.domainErrors[key] = nil
                return true
            } catch {
                guard self.isCurrentGeneration(generation) else { return false }
                self.recordDomainError(error, key: key)
                // Missing optional endpoints count as completed refreshes,
                // avoiding repeated probes on older servers until the TTL expires.
                return self.isUnsupportedDomain(error)
            }
        }
    }

    public func refreshPlatformOverview() async {
        let generation = loginGeneration
        guard !isDemoMode, apiClient != nil else { return }
        isRefreshingDomain = true
        defer { if loginGeneration == generation { isRefreshingDomain = false } }
        async let agents: Void = loadAgentsIfNeeded(force: true)
        async let automations: Void = loadAutomationsAndWorkItemsIfNeeded(force: true)
        async let capabilities: Void = loadCapabilitiesIfNeeded(force: true)
        async let observability: Void = loadObservabilityIfNeeded(force: true)
        _ = await (agents, automations, capabilities, observability)
        guard isCurrentGeneration(generation) else { return }
        if let jid = selectedWorkspaceJid { await refreshMemory(workspaceJid: jid) }
        guard isCurrentGeneration(generation) else { return }
        let failed = Self.domainNames.keys.sorted().filter { domainErrors[$0] != nil }
        if !failed.isEmpty {
            showToast("部分平台数据加载失败：" + failed.compactMap { Self.domainNames[$0] }.joined(separator: "、"))
        }
    }

    public func loadAgentsIfNeeded(force: Bool = false) async {
        let generation = loginGeneration
        guard !isDemoMode, let client = apiClient else { return }
        isLoadingAgents = true
        defer { if loginGeneration == generation { isLoadingAgents = false } }
        async let agents: Void = refreshDomain("agents", ttl: 30, force: force, generation: generation, fetch: {
            try await client.fetchAgentProfiles()
        }, apply: { value in
            self.agentProfiles = value
            HCStateCache.saveIfChanged("agent_profiles", value: value, in: self.stateCacheDirectory)
        })
        await agents
    }

    public func loadAutomationsAndWorkItemsIfNeeded(force: Bool = false) async {
        let generation = loginGeneration
        guard !isDemoMode, let client = apiClient else { return }
        isLoadingAutomations = true
        defer { if loginGeneration == generation { isLoadingAutomations = false } }
        async let automations: Void = refreshDomain("automations", ttl: 30, force: force, generation: generation, fetch: {
            try await client.fetchAutomations()
        }, apply: { value in
            self.automations = value.filter { !self.deletedAutomationIds.contains($0.id) }
            HCStateCache.saveIfChanged("automations", value: self.automations, in: self.stateCacheDirectory)
        })
        async let workItems: Void = refreshDomain("workItems", ttl: 30, force: force, generation: generation, fetch: {
            try await client.fetchWorkItems()
        }, apply: { value in
            self.workItems = value.map { fetched in
                if let live = self.workItemDetailsById[fetched.id], (live.updatedAt ?? "") > (fetched.updatedAt ?? "") { return live }
                return fetched
            }
            for item in self.workItems { self.workItemDetailsById[item.id] = item }
            self.loadedPlatformCounts.insert(.workItems)
            HCStateCache.saveIfChanged("work_items", value: value, in: self.stateCacheDirectory)
        })
        _ = await (automations, workItems)
    }

    public func loadChatSkillsIfNeeded() async {
        let generation = loginGeneration
        guard !isDemoMode, let client = apiClient else { return }
        await refreshDomain("skills", ttl: 45, force: false, generation: generation, fetch: {
            try await client.fetchSkills()
        }, apply: { self.skills = $0 })
    }

    public func loadCapabilitiesIfNeeded(force: Bool = false) async {
        let generation = loginGeneration
        guard !isDemoMode, let client = apiClient else { return }
        isLoadingCapabilities = true
        defer { if loginGeneration == generation { isLoadingCapabilities = false } }
        async let skills: Void = refreshDomain("skills", ttl: 45, force: force, generation: generation, fetch: {
            try await client.fetchSkills()
        }, apply: { value in
            self.skills = value
            self.loadedPlatformCounts.insert(.skills)
        })
        async let mcp: Void = refreshDomain("mcp", ttl: 45, force: force, generation: generation, fetch: {
            try await client.fetchMcpServers()
        }, apply: { value in
            self.mcpServers = value
            self.loadedPlatformCounts.insert(.mcpServers)
        })
        async let plugins: Void = refreshDomain("plugins", ttl: 45, force: force, generation: generation, fetch: {
            try await client.fetchPlugins()
        }, apply: { value in
            self.plugins = value
            self.loadedPlatformCounts.insert(.plugins)
        })
        async let channels: Void = refreshDomain("channels", ttl: 45, force: force, generation: generation, fetch: {
            try await client.fetchChannelAccounts()
        }, apply: { value in
            self.channelAccounts = value
            self.loadedPlatformCounts.insert(.channels)
        })
        _ = await (skills, mcp, plugins, channels)
    }

    public func loadObservabilityIfNeeded(force: Bool = false) async {
        let generation = loginGeneration
        guard !isDemoMode, let client = apiClient else { return }
        isLoadingObservability = true
        defer { if loginGeneration == generation { isLoadingObservability = false } }
        async let usage: Void = refreshDomain("usage", ttl: 30, force: force, generation: generation, fetch: {
            try await client.fetchUsageSummary()
        }, apply: { value in
            self.usageSummary = value
        })
        async let monitor: Void = refreshDomain("monitor", ttl: 30, force: force, generation: generation, fetch: {
            try await client.fetchMonitorStatus()
        }, apply: { value in
            self.monitorStatus = value
        })
        _ = await (usage, monitor)
    }

    public func refreshMemory(workspaceJid: String, query: String? = nil) async {
        _ = await refreshMemory(workspaceJid: workspaceJid, query: query, generation: loginGeneration)
    }

    /// Returns freshness only for successful or unsupported endpoints in the current identity/workspace.
    private func refreshMemory(workspaceJid: String, query: String?, generation: UUID) async -> Bool {
        guard isCurrentGeneration(generation) else { return false }
        if isDemoMode {
            if let q = query?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
                memoryItems = HappyClawFixtures.memories.filter {
                    $0.title.localizedCaseInsensitiveContains(q) || $0.content.localizedCaseInsensitiveContains(q)
                }
            } else {
                memoryItems = HappyClawFixtures.memories
            }
            return true
        }
        guard let client = apiClient else { return false }
        do {
            let items = try await client.fetchMemoryItems(workspaceJid: workspaceJid, query: query)
            guard isCurrentGeneration(generation), selectedWorkspaceJid == workspaceJid else { return false }
            memoryItems = items
            if query == nil { loadedMemoryWorkspaceJid = workspaceJid }
            domainErrors["memory"] = nil
            return true
        } catch {
            guard isCurrentGeneration(generation) else { return false }
            guard selectedWorkspaceJid == workspaceJid else { return false }
            recordDomainError(error, key: "memory")
            return isUnsupportedDomain(error)
        }
    }

    public static func isValidMemory(title: String, content: String) -> Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    @discardableResult
    public func addMemory(kind: MemoryKind, title: String, content: String) async -> Bool {
        domainErrors["memoryAction"] = nil
        let generation = loginGeneration
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isValidMemory(title: title, content: content) else {
            domainErrors["memoryAction"] = "请填写标题和正文"
            return false
        }

        if isDemoMode {
            let item = WorkspaceMemoryItem(
                id: "mem-\(UUID().uuidString.prefix(6))",
                kind: kind,
                title: trimmedTitle,
                content: trimmedContent,
                revision: 1,
                updatedAt: "2026-12-05"
            )
            memoryItems.insert(item, at: 0)
            showToast("已保存工作区记忆")
            return true
        }

        guard let wsJid = selectedWorkspaceJid, let client = apiClient else { domainErrors["memoryAction"] = "请先连接服务器并选择工作区"; return false }
        do {
            let item = try await client.createMemoryItem(workspaceJid: wsJid, kind: kind, title: trimmedTitle, content: trimmedContent)
            guard self.isCurrentGeneration(generation) else { return false }
            if selectedWorkspaceJid == wsJid { memoryItems.insert(item, at: 0) }
            showToast("已保存工作区记忆")
            return true
        } catch {
            guard self.isCurrentGeneration(generation) else { return false }
            domainErrors["memoryAction"] = error.localizedDescription
            return false
        }
    }

    public func forgetMemory(_ item: WorkspaceMemoryItem) async {
        let generation = loginGeneration
        domainErrors["memoryAction"] = nil
        if isDemoMode {
            memoryItems.removeAll { $0.id == item.id }
            showToast("已遗忘该条记忆")
            return
        }
        guard let wsJid = selectedWorkspaceJid, let client = apiClient else { domainErrors["memoryAction"] = "请先连接服务器并选择工作区"; return }
        do {
            try await client.forgetMemoryItem(
                workspaceJid: wsJid,
                itemId: item.id,
                expectedRevision: item.revision,
                reason: "User deleted from iOS app"
            )
            guard self.isCurrentGeneration(generation) else { return }
            if selectedWorkspaceJid == wsJid { memoryItems.removeAll { $0.id == item.id } }
            showToast("已遗忘该条记忆")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            domainErrors["memoryAction"] = error.localizedDescription
        }
    }

    public func toggleAutomation(_ item: AutomationItem) async {
        domainErrors["automationAction"] = nil
        let generation = loginGeneration
        guard !workflowBusyKeys.contains("automationAction") else { return }
        workflowBusyKeys.insert("automationAction")
        defer { if isCurrentGeneration(generation) { workflowBusyKeys.remove("automationAction") } }
        let nextStatus = item.isActive ? "paused" : "active"
        let previousSnapshot = automations
        if let idx = automations.firstIndex(where: { $0.id == item.id }) {
            let old = automations[idx]
            var updated = AutomationItem(
                id: old.id,
                name: old.name,
                prompt: old.prompt,
                status: nextStatus,
                schedule: old.schedule,
                silentWhenIdle: old.silentWhenIdle,
                nextRunAt: nextStatus == "active" ? "即将重新计算" : "已暂停",
                lastRunAt: old.lastRunAt,
                lastRunStatus: old.lastRunStatus,
                workspaceJid: old.workspaceJid,
                revision: old.revision
            )
            updated.sessionMode = old.sessionMode
            updated.targetSessionJid = old.targetSessionJid
            updated.execution = old.execution
            updated.stopWhen = old.stopWhen
            updated.endAt = old.endAt
            automations[idx] = updated
        }
        guard !isDemoMode else {
            showToast(nextStatus == "active" ? "已恢复自动化「\(item.name)」" : "已暂停自动化「\(item.name)」")
            return
        }
        guard let client = apiClient else {
            automations = previousSnapshot
            domainErrors["automationAction"] = "尚未连接服务器"
            return
        }
        do {
            if item.isActive {
                try await client.pauseAutomation(id: item.id)
                guard self.isCurrentGeneration(generation) else { return }
            } else {
                try await client.resumeAutomation(id: item.id)
                guard self.isCurrentGeneration(generation) else { return }
            }
            let fresh = try await client.fetchAutomations()
            guard self.isCurrentGeneration(generation) else { return }
            automations = fresh.filter { !deletedAutomationIds.contains($0.id) }
            guard isCurrentGeneration(generation) else { return }
            showToast(nextStatus == "active" ? "已恢复自动化「\(item.name)」" : "已暂停自动化「\(item.name)」")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            automations = previousSnapshot
            domainErrors["automationAction"] = error.localizedDescription
        }
    }

    public func runAutomationNow(_ item: AutomationItem) async {
        domainErrors["automationAction"] = nil
        let generation = loginGeneration
        guard !workflowBusyKeys.contains("automationAction") else { return }
        workflowBusyKeys.insert("automationAction")
        defer { if isCurrentGeneration(generation) { workflowBusyKeys.remove("automationAction") } }
        if isDemoMode {
            let record = AutomationRunRecord(
                id: "run-\(UUID().uuidString.prefix(6))",
                status: "succeeded",
                startedAt: "刚刚",
                finishedAt: "刚刚",
                summary: "手动触发完成，所有检查项均通过。",
                silenced: false
            )
            var list = automationRunsById[item.id] ?? []
            list.insert(record, at: 0)
            automationRunsById[item.id] = list
            showToast("已立即触发「\(item.name)」")
            return
        }
        guard let client = apiClient else { domainErrors["automationAction"] = "尚未连接服务器"; return }
        do {
            try await client.runAutomationNow(id: item.id)
            guard self.isCurrentGeneration(generation) else { return }
            await loadAutomationRuns(id: item.id)
            guard self.isCurrentGeneration(generation) else { return }
            showToast("已立即触发「\(item.name)」")
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            domainErrors["automationAction"] = error.localizedDescription
        }
    }

    public func toggleSkill(_ skill: SkillItem) async {
        let generation = loginGeneration
        let target = !skill.enabled
        let previous = skills
        if let idx = skills.firstIndex(where: { $0.id == skill.id }) {
            skills[idx] = SkillItem(id: skill.id, name: skill.name, description: skill.description, source: skill.source, enabled: target)
        }
        guard !isDemoMode, let client = apiClient else { return }
        do {
            try await client.toggleSkill(id: skill.id, enabled: target)
            guard self.isCurrentGeneration(generation) else { return }
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            skills = previous
            showToast("无法更改技能状态：\(error.localizedDescription)")
        }
    }

    public func toggleMcpServer(_ server: McpServerItem) async {
        let generation = loginGeneration
        let target = !server.enabled
        let previous = mcpServers
        if let idx = mcpServers.firstIndex(where: { $0.id == server.id }) {
            mcpServers[idx] = McpServerItem(
                id: server.id,
                name: server.name,
                transport: server.transport,
                status: target ? "connected" : "disabled",
                enabled: target,
                toolCount: server.toolCount
            )
        }
        guard !isDemoMode, let client = apiClient else { return }
        do {
            try await client.toggleMcpServer(id: server.id, enabled: target)
            guard self.isCurrentGeneration(generation) else { return }
        } catch {
            guard self.isCurrentGeneration(generation) else { return }
            mcpServers = previous
            showToast("无法更改 MCP 状态：\(error.localizedDescription)")
        }
    }

    public func showToast(_ text: String) {
        let generation = loginGeneration
        if text.contains("失败") || text.contains("错误") {
            HCHaptics.error()
        }
        platformToast = text
        Task {
            try? await Task.sleep(for: .seconds(2.4))
            guard self.isCurrentGeneration(generation) else { return }
            if platformToast == text {
                platformToast = nil
            }
        }
    }

}
