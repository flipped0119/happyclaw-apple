import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

@MainActor
extension AppStore {
    // MARK: - Platform Domains Sync

    /// Initial hub loads share the same domain TTLs and in-flight requests as detail pages.
    public func loadPlatformOverviewIfNeeded() async {
        async let capabilities: Void = loadCapabilitiesIfNeeded()
        async let workItems: Void = loadAutomationsAndWorkItemsIfNeeded()
        async let observability: Void = loadObservabilityIfNeeded()
        if !isDemoMode, let client = apiClient, let workspaceJid = selectedWorkspaceJid {
            await refreshCoalescer.run(key: "memory-\(workspaceJid)", ttl: 30) {
                guard let items = try? await client.fetchMemoryItems(workspaceJid: workspaceJid) else { return false }
                guard self.selectedWorkspaceJid == workspaceJid else { return false }
                self.memoryItems = items
                self.loadedMemoryWorkspaceJid = workspaceJid
                return true
            }
        }
        _ = await (capabilities, workItems, observability)
    }

    public func refreshPlatformOverview() async {
        guard !isDemoMode, let client = apiClient else { return }
        isRefreshingDomain = true
        defer { isRefreshingDomain = false }

        async let agentsTask = try? client.fetchAgentProfiles()
        async let autoTask = try? client.fetchAutomations()
        async let workTask = try? client.fetchWorkItems()
        async let skillsTask = try? client.fetchSkills()
        async let mcpTask = try? client.fetchMcpServers()
        async let pluginsTask = try? client.fetchPlugins()
        async let channelsTask = try? client.fetchChannelAccounts()
        async let usageTask = try? client.fetchUsageSummary()
        async let monitorTask = try? client.fetchMonitorStatus()

        if let v = await agentsTask {
            agentProfiles = v
            HCStateCache.saveIfChanged("agent_profiles", value: v, in: stateCacheDirectory)
        }
        if let v = await autoTask {
            automations = v
            HCStateCache.saveIfChanged("automations", value: v, in: stateCacheDirectory)
        }
        if let v = await workTask {
            workItems = v
            loadedPlatformCounts.insert(.workItems)
            HCStateCache.saveIfChanged("work_items", value: v, in: stateCacheDirectory)
        }
        if let v = await skillsTask { skills = v; loadedPlatformCounts.insert(.skills) }
        if let v = await mcpTask { mcpServers = v; loadedPlatformCounts.insert(.mcpServers) }
        if let v = await pluginsTask { plugins = v; loadedPlatformCounts.insert(.plugins) }
        if let v = await channelsTask { channelAccounts = v; loadedPlatformCounts.insert(.channels) }
        if let v = await usageTask { usageSummary = v }
        if let v = await monitorTask { monitorStatus = v }
        if let wsJid = selectedWorkspaceJid {
            await refreshMemory(workspaceJid: wsJid)
        }
    }

    public func loadAgentsIfNeeded(force: Bool = false) async {
        guard !isDemoMode, let client = apiClient else { return }
        await refreshCoalescer.run(key: "agents", ttl: 30, force: force) {
            self.isLoadingAgents = true
            defer { self.isLoadingAgents = false }
            do {
                let profiles = try await client.fetchAgentProfiles()
                self.agentProfiles = profiles
                HCStateCache.saveIfChanged("agent_profiles", value: profiles, in: self.stateCacheDirectory)
                return true
            } catch {
                self.showToast("加载智能体失败：\(error.localizedDescription)")
                return false
            }
        }
    }

    public func loadAutomationsAndWorkItemsIfNeeded(force: Bool = false) async {
        guard !isDemoMode, let client = apiClient else { return }
        await refreshCoalescer.run(key: "automations", ttl: 30, force: force) {
            self.isLoadingAutomations = true
            defer { self.isLoadingAutomations = false }
            async let autoTask = try? client.fetchAutomations()
            async let workTask = try? client.fetchWorkItems()
            var ok = false
            if let autos = await autoTask {
                self.automations = autos
                HCStateCache.saveIfChanged("automations", value: autos, in: self.stateCacheDirectory)
                ok = true
            }
            if let items = await workTask {
                self.workItems = items
                self.loadedPlatformCounts.insert(.workItems)
                HCStateCache.saveIfChanged("work_items", value: items, in: self.stateCacheDirectory)
                ok = true
            }
            return ok
        }
    }

    public func loadCapabilitiesIfNeeded(force: Bool = false) async {
        guard !isDemoMode, let client = apiClient else { return }
        await refreshCoalescer.run(key: "capabilities", ttl: 45, force: force) {
            self.isLoadingCapabilities = true
            defer { self.isLoadingCapabilities = false }
            async let skillsTask = try? client.fetchSkills()
            async let mcpTask = try? client.fetchMcpServers()
            async let pluginsTask = try? client.fetchPlugins()
            async let channelsTask = try? client.fetchChannelAccounts()
            var ok = false
            if let v = await skillsTask { self.skills = v; self.loadedPlatformCounts.insert(.skills); ok = true }
            if let v = await mcpTask { self.mcpServers = v; self.loadedPlatformCounts.insert(.mcpServers); ok = true }
            if let v = await pluginsTask { self.plugins = v; self.loadedPlatformCounts.insert(.plugins); ok = true }
            if let v = await channelsTask { self.channelAccounts = v; self.loadedPlatformCounts.insert(.channels); ok = true }
            return ok
        }
    }

    public func loadObservabilityIfNeeded(force: Bool = false) async {
        guard !isDemoMode, let client = apiClient else { return }
        await refreshCoalescer.run(key: "observability", ttl: 30, force: force) {
            self.isLoadingObservability = true
            defer { self.isLoadingObservability = false }
            async let usageTask = try? client.fetchUsageSummary()
            async let monitorTask = try? client.fetchMonitorStatus()
            var ok = false
            if let v = await usageTask { self.usageSummary = v; ok = true }
            if let v = await monitorTask { self.monitorStatus = v; ok = true }
            return ok
        }
    }

    public func refreshMemory(workspaceJid: String, query: String? = nil) async {
        if isDemoMode {
            if let q = query?.trimmingCharacters(in: .whitespacesAndNewlines), !q.isEmpty {
                memoryItems = HappyClawFixtures.memories.filter {
                    $0.title.localizedCaseInsensitiveContains(q) || $0.content.localizedCaseInsensitiveContains(q)
                }
            } else {
                memoryItems = HappyClawFixtures.memories
            }
            return
        }
        guard let client = apiClient else { return }
        if let items = try? await client.fetchMemoryItems(workspaceJid: workspaceJid, query: query) {
            memoryItems = items
            if query == nil { loadedMemoryWorkspaceJid = workspaceJid }
        }
    }

    public func addMemory(kind: MemoryKind, title: String, content: String) async {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedContent = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, !trimmedContent.isEmpty else { return }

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
            return
        }

        guard let wsJid = selectedWorkspaceJid, let client = apiClient else { return }
        do {
            let item = try await client.createMemoryItem(workspaceJid: wsJid, kind: kind, title: trimmedTitle, content: trimmedContent)
            memoryItems.insert(item, at: 0)
            showToast("已保存工作区记忆")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func forgetMemory(_ item: WorkspaceMemoryItem) async {
        if isDemoMode {
            memoryItems.removeAll { $0.id == item.id }
            showToast("已遗忘该条记忆")
            return
        }
        guard let wsJid = selectedWorkspaceJid, let client = apiClient else { return }
        do {
            try await client.forgetMemoryItem(
                workspaceJid: wsJid,
                itemId: item.id,
                expectedRevision: item.revision,
                reason: "User deleted from iOS app"
            )
            memoryItems.removeAll { $0.id == item.id }
            showToast("已遗忘该条记忆")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func toggleAutomation(_ item: AutomationItem) async {
        let nextStatus = item.isActive ? "paused" : "active"
        let previousSnapshot = automations
        if let idx = automations.firstIndex(where: { $0.id == item.id }) {
            let old = automations[idx]
            automations[idx] = AutomationItem(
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
        }
        guard !isDemoMode, let client = apiClient else {
            showToast(nextStatus == "active" ? "已恢复自动化「\(item.name)」" : "已暂停自动化「\(item.name)」")
            return
        }
        do {
            if item.isActive {
                try await client.pauseAutomation(id: item.id)
            } else {
                try await client.resumeAutomation(id: item.id)
            }
            if let fresh = try? await client.fetchAutomations() {
                automations = fresh
            }
            showToast(nextStatus == "active" ? "已恢复自动化「\(item.name)」" : "已暂停自动化「\(item.name)」")
        } catch {
            automations = previousSnapshot
            chatError = error.localizedDescription
        }
    }

    public func runAutomationNow(_ item: AutomationItem) async {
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
        guard let client = apiClient else { return }
        do {
            try await client.runAutomationNow(id: item.id)
            showToast("已立即触发「\(item.name)」")
        } catch {
            chatError = error.localizedDescription
        }
    }

    public func createAutomation(
        name: String,
        prompt: String,
        scheduleKind: String,
        cronExpr: String? = nil,
        intervalMs: Int? = nil,
        silentWhenIdle: Bool = true
    ) async -> Bool {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedPrompt.isEmpty else { return false }

        if isDemoMode {
            let created = AutomationItem(
                id: "auto-\(UUID().uuidString.prefix(6))",
                name: trimmedName,
                prompt: trimmedPrompt,
                status: "active",
                schedule: AutomationSchedule(kind: scheduleKind, cronExpr: cronExpr, intervalMs: intervalMs),
                silentWhenIdle: silentWhenIdle,
                nextRunAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600)),
                workspaceJid: selectedWorkspaceJid
            )
            automations.insert(created, at: 0)
            showToast("已创建定时自动化「\(trimmedName)」")
            return true
        }

        guard let client = apiClient, let wsJid = selectedWorkspaceJid ?? workspaces.first?.jid else {
            showToast("请先选择一个工作区")
            return false
        }
        do {
            let created = try await client.createAutomation(
                workspaceJid: wsJid,
                name: trimmedName,
                prompt: trimmedPrompt,
                scheduleKind: scheduleKind,
                cronExpr: cronExpr,
                intervalMs: intervalMs,
                silentWhenIdle: silentWhenIdle
            )
            automations.insert(created, at: 0)
            showToast("已创建定时自动化「\(created.name)」")
            return true
        } catch {
            showToast("创建自动化失败：\(error.localizedDescription)")
            return false
        }
    }

    static let cloudDiagnosticsBundleKey = "happyclaw.diagnostics.latest_bundle.v1"

    /// Uploads a pattern-redacted diagnostic & crash bundle to the active HappyClaw workspace so it can be
    /// inspected directly from Web or any agent conversation. Builds the text off the main thread.
    public func uploadDiagnosticsBundleToActiveWorkspace() async {
        let host = URL(string: serverURLString)?.host
        let mode = isDemoMode ? "Demo" : "Live"
        let connected = wsConnected ? "true" : "false"
        let activeModel = activeModelSummary.model
        let bundleText = await Task.detached(priority: .utility) {
            HCCrashDiagnosticsCenter.shared.buildDiagnosticBundleText(
                serverHost: host,
                extraContext: [
                    "ConnectionMode": mode,
                    "WebSocketConnected": connected,
                    "ActiveModel": activeModel,
                ]
            )
        }.value
        let stamp = Int(Date().timeIntervalSince1970)
        let fileName = "happyclaw-diagnostics-\(stamp).txt"
        await uploadFileToActiveWorkspace(
            fileName: fileName,
            data: Data(bundleText.utf8),
            mimeType: "text/plain",
            insertReference: false
        )
    }

    /// Writes a UTF-8 bounded (<= 16 KiB) pattern-redacted crash & diagnostic summary to iCloud KVS
    /// so it can be inspected from `MonitorFeatureView` on your other Apple devices.
    @discardableResult
    public func syncLatestCrashSummaryToCloud() async -> Bool {
        guard iCloudSyncEnabled, cloudSyncEngine.isAvailable, cloudStore.isAvailable else {
            showToast("当前未启用 iCloud 同步，请改用「导出分享」或「上传到工作区」")
            return false
        }
        let host = URL(string: serverURLString)?.host
        let boundedText = await Task.detached(priority: .utility) {
            let full = HCCrashDiagnosticsCenter.shared.buildDiagnosticBundleText(serverHost: host)
            return HCCrashDiagnosticsCenter.utf8Prefix(full, maxBytes: 16_000)
        }.value
        cloudStore.set(Data(boundedText.utf8), forKey: Self.cloudDiagnosticsBundleKey)
        _ = cloudStore.synchronize()
        cloudSyncedCrashSummary = boundedText
        showToast("已同步脱敏诊断摘要至 iCloud（\(boundedText.utf8.count) 字节）")
        return true
    }

    /// Loads the latest cross-device crash & diagnostic summary synced via iCloud KVS.
    @discardableResult
    public func loadCloudSyncedCrashSummary() -> String? {
        guard iCloudSyncEnabled, cloudStore.isAvailable else {
            cloudSyncedCrashSummary = nil
            return nil
        }
        _ = cloudStore.synchronize()
        guard let data = cloudStore.data(forKey: Self.cloudDiagnosticsBundleKey),
              !data.isEmpty else {
            cloudSyncedCrashSummary = nil
            return nil
        }
        let decoded = HCDiagnosticsLog.redactSecrets(String(decoding: data, as: UTF8.self))
        cloudSyncedCrashSummary = decoded
        return decoded
    }

    public func toggleSkill(_ skill: SkillItem) async {
        let target = !skill.enabled
        let previous = skills
        if let idx = skills.firstIndex(where: { $0.id == skill.id }) {
            skills[idx] = SkillItem(id: skill.id, name: skill.name, description: skill.description, source: skill.source, enabled: target)
        }
        guard !isDemoMode, let client = apiClient else { return }
        do {
            try await client.toggleSkill(id: skill.id, enabled: target)
        } catch {
            skills = previous
            showToast("无法更改技能状态：\(error.localizedDescription)")
        }
    }

    public func toggleMcpServer(_ server: McpServerItem) async {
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
        } catch {
            mcpServers = previous
            showToast("无法更改 MCP 状态：\(error.localizedDescription)")
        }
    }

    public func fetchActiveGitStatus(
        workspaceJid: String,
        sessionId: String?
    ) async -> Result<GitStatusSnapshot, any Error> {
        guard let client = apiClient else {
            return .failure(NSError(domain: "HappyClawGit", code: -1, userInfo: [NSLocalizedDescriptionKey: "未连接到 HappyClaw 服务器"]))
        }
        do {
            return .success(try await client.fetchGitStatus(workspaceJid: workspaceJid, sessionId: sessionId))
        } catch {
            return .failure(error)
        }
    }

    public func fetchActiveGitDiff(
        workspaceJid: String,
        sessionId: String?,
        filePath: String,
        origPath: String? = nil
    ) async -> Result<GitFileDiff, any Error> {
        guard let client = apiClient else {
            return .failure(NSError(domain: "HappyClawGit", code: -1, userInfo: [NSLocalizedDescriptionKey: "未连接到 HappyClaw 服务器"]))
        }
        do {
            return .success(try await client.fetchGitFileDiff(
                workspaceJid: workspaceJid,
                sessionId: sessionId,
                filePath: filePath,
                origPath: origPath
            ))
        } catch {
            return .failure(error)
        }
    }

    public func showToast(_ text: String) {
        if text.contains("失败") || text.contains("错误") {
            HCHaptics.error()
        }
        platformToast = text
        Task {
            try? await Task.sleep(for: .seconds(2.4))
            if platformToast == text {
                platformToast = nil
            }
        }
    }

    // MARK: - Workspace Files & Host Working Directory Operations

    func fetchWorkspaceFilesList(
        workspaceJid: String,
        sessionId: String?,
        subpath: String = ""
    ) async -> Result<[WorkspaceFileEntry], Error> {
        guard let client = apiClient else {
            return .failure(HappyClawAPIError.unauthorized)
        }
        do {
            let items = try await client.fetchWorkspaceFiles(
                workspaceJid: workspaceJid,
                sessionId: sessionId,
                subpath: subpath
            )
            if subpath.isEmpty && (sessionId == nil || sessionId?.isEmpty == true) {
                filesByWorkspace[workspaceJid] = items
            }
            return .success(items)
        } catch {
            return .failure(error)
        }
    }

    func fetchWorkspaceFileContent(
        workspaceJid: String,
        sessionId: String?,
        relativePath: String
    ) async -> Result<WorkspaceFileContent, Error> {
        guard let client = apiClient else {
            return .failure(HappyClawAPIError.unauthorized)
        }
        do {
            return .success(try await client.fetchWorkspaceFileContent(
                workspaceJid: workspaceJid,
                sessionId: sessionId,
                relativePath: relativePath
            ))
        } catch {
            return .failure(error)
        }
    }

    func saveWorkspaceFileContent(
        workspaceJid: String,
        sessionId: String?,
        relativePath: String,
        content: String
    ) async -> Result<Void, Error> {
        guard let client = apiClient else {
            return .failure(HappyClawAPIError.unauthorized)
        }
        do {
            try await client.saveWorkspaceFileContent(
                workspaceJid: workspaceJid,
                sessionId: sessionId,
                relativePath: relativePath,
                content: content
            )
            showToast("已保存 \((relativePath as NSString).lastPathComponent)")
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    func fetchWorkspaceFilePreviewData(
        workspaceJid: String,
        sessionId: String?,
        relativePath: String
    ) async -> Result<(data: Data, contentType: String?), Error> {
        guard let client = apiClient else {
            return .failure(HappyClawAPIError.unauthorized)
        }
        do {
            return .success(try await client.fetchWorkspaceFilePreviewData(
                workspaceJid: workspaceJid,
                sessionId: sessionId,
                relativePath: relativePath
            ))
        } catch {
            return .failure(error)
        }
    }

    func uploadWorkspaceFileToDirectory(
        workspaceJid: String,
        sessionId: String?,
        subpath: String,
        filename: String,
        mimeType: String,
        data: Data
    ) async -> Result<[UploadedFileResult], Error> {
        guard let client = apiClient else {
            return .failure(HappyClawAPIError.unauthorized)
        }
        do {
            let uploaded = try await client.uploadWorkspaceFile(
                workspaceJid: workspaceJid,
                fileName: filename,
                data: data,
                mimeType: mimeType,
                subpath: subpath,
                sessionId: sessionId
            )
            showToast("已上传 \(filename)")
            return .success(uploaded)
        } catch {
            return .failure(error)
        }
    }

    func createWorkspaceSubdirectory(
        workspaceJid: String,
        sessionId: String?,
        parentPath: String,
        name: String
    ) async -> Result<Void, Error> {
        guard let client = apiClient else {
            return .failure(HappyClawAPIError.unauthorized)
        }
        do {
            try await client.createWorkspaceDirectory(
                workspaceJid: workspaceJid,
                sessionId: sessionId,
                parentPath: parentPath,
                name: name
            )
            showToast("已新建文件夹「\(name)」")
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    func deleteWorkspaceFileEntry(
        workspaceJid: String,
        sessionId: String?,
        relativePath: String
    ) async -> Result<Void, Error> {
        guard let client = apiClient else {
            return .failure(HappyClawAPIError.unauthorized)
        }
        do {
            try await client.deleteWorkspaceFile(
                workspaceJid: workspaceJid,
                sessionId: sessionId,
                relativePath: relativePath
            )
            showToast("已删除 \((relativePath as NSString).lastPathComponent)")
            return .success(())
        } catch {
            return .failure(error)
        }
    }

    func openWorkspaceDirectoryOnHost(
        workspaceJid: String,
        sessionId: String?,
        subpath: String = ""
    ) async {
        if isDemoMode {
            showToast("演示模式：已在宿主机打开目录")
            return
        }
        guard let client = apiClient else { return }
        do {
            try await client.openWorkspaceDirectoryOnHost(
                workspaceJid: workspaceJid,
                sessionId: sessionId,
                subpath: subpath
            )
            showToast("已在宿主机访达中打开目录")
        } catch {
            chatError = error.localizedDescription
        }
    }

    func browseHostDirectories(path: String? = nil) async -> Result<HostDirectoryListing, Error> {
        if isDemoMode {
            return .success(
                HostDirectoryListing(
                    currentPath: path ?? "/workspace",
                    parentPath: path == nil ? nil : "/workspace",
                    directories: [
                        HostDirectoryEntry(name: "code", path: "/workspace/code", hasChildren: true),
                        HostDirectoryEntry(name: "docs", path: "/workspace/docs", hasChildren: false),
                        HostDirectoryEntry(name: "research", path: "/workspace/research", hasChildren: true),
                    ],
                    hasAllowlist: true
                )
            )
        }
        guard let client = apiClient else {
            return .failure(HappyClawAPIError.unauthorized)
        }
        do {
            return .success(try await client.browseHostDirectories(path: path))
        } catch {
            return .failure(error)
        }
    }

    func createHostDirectory(parentPath: String, name: String) async -> Result<CreatedHostDirectory, Error> {
        if isDemoMode {
            let created = CreatedHostDirectory(path: "\(parentPath)/\(name)", name: name)
            showToast("已创建目录「\(name)」")
            return .success(created)
        }
        guard let client = apiClient else {
            return .failure(HappyClawAPIError.unauthorized)
        }
        do {
            let created = try await client.createHostDirectory(parentPath: parentPath, name: name)
            showToast("已创建目录「\(created.name)」")
            return .success(created)
        } catch {
            return .failure(error)
        }
    }
}
