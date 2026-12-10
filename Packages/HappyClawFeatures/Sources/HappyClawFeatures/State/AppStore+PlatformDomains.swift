import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
import HappyClawSession

@MainActor
extension AppStore {
    // MARK: - Platform Domains Sync

    /// 「设置」页只预热仍在原生 App 中展示的数据。
    public func loadPlatformOverviewIfNeeded() async {
        await loadAutomationsAndWorkItemsIfNeeded()
    }

    private static let domainNames = [PlatformDomainKey.workItems: "工作项"]

    private func isUnsupportedDomain(_ error: any Error) -> Bool {
        guard let apiErr = error as? HappyClawAPIError else { return false }
        if let known = apiErr.knownCode { return known.isMissingRouteCode }
        return apiErr.statusCode == 404 || apiErr.statusCode == 405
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
        scope: AccountTaskScope,
        fetch: @escaping @Sendable () async throws -> Value,
        apply: @escaping @MainActor (Value) -> Void
    ) async {
        guard scope.isActive else { return }
        await refreshCoalescer.run(key: key, ttl: ttl, force: force) {
            guard scope.isActive else { return false }
            do {
                let value = try await fetch()
                guard scope.isActive else { return false }
                apply(value)
                self.domainErrors[key] = nil
                return true
            } catch {
                guard scope.isActive else { return false }
                self.recordDomainError(error, key: key)
                // Missing optional endpoints count as completed refreshes,
                // avoiding repeated probes on older servers until the TTL expires.
                return self.isUnsupportedDomain(error)
            }
        }
    }

    public func refreshPlatformOverview() async {
        let scope = taskScope
        guard apiClient != nil else { return }
        let busyRequest = beginBusy(\.isRefreshingDomain)
        defer { endBusy(\.isRefreshingDomain, request: busyRequest, scope: scope) }
        await loadAutomationsAndWorkItemsIfNeeded(force: true)
        guard scope.isActive else { return }
        let failed = [sharedData.automationsStore.overviewError.map { _ in "自动化" }, domainErrors[PlatformDomainKey.workItems].map { _ in "工作项" }].compactMap { $0 }
        if !failed.isEmpty { showToast("部分平台数据加载失败：" + failed.joined(separator: "、")) }
    }

    public func loadAutomationsAndWorkItemsIfNeeded(force: Bool = false) async {
        let scope = taskScope
        guard scope.isActive, let client = apiClient else { return }
        async let automations: Void = sharedData.automationsStore.loadOverview(access: AutomationAccess(store: self), force: force)
        async let workItems: Void = refreshDomain(PlatformDomainKey.workItems, ttl: 30, force: force, scope: scope, fetch: {
            try await client.fetchWorkItems()
        }, apply: { value in
            self.sharedData.workItemsStore.applyOverview(value)
            self.loadedPlatformCounts.insert(.workItems)
            self.saveStateCacheIfChanged("work_items", value: self.sharedData.workItemsStore.items)
        })
        _ = await (automations, workItems)
    }

    public func loadChatSkillsIfNeeded() async {
        let scope = taskScope
        guard scope.isActive, let client = apiClient else { return }
        await refreshCoalescer.run(key: "chat-skills", ttl: 45) {
            guard scope.isActive else { return false }
            do {
                let loaded = try await client.fetchSkills()
                guard scope.isActive, self.apiClient === client else { return false }
                self.skills = loaded
                return true
            } catch {
                // 旧服务器可不提供技能列表；失败不写入平台管理页的错误状态。
                return scope.isActive && self.isUnsupportedDomain(error)
            }
        }
    }

    public func showToast(_ text: String) {
        let scope = taskScope
        if text.contains("失败") || text.contains("错误") {
            HCHaptics.error()
        }
        platformToast = text
        taskScope.spawnKeyed("toast-dismiss") { [weak self] in
            try? await Task.sleep(for: .seconds(2.4))
            guard let self, scope.isActive else { return }
            if self.platformToast == text {
                self.platformToast = nil
            }
        }
    }

    // MARK: - Workspace Files & Host Working Directory Extensions (Reusing ReviewAPI & WorkflowAPI)

    func fetchWorkspaceFilesList(
        workspaceJid: String,
        sessionId: String?,
        subpath: String = ""
    ) async -> Result<[WorkspaceFileEntry], Error> {
        guard let client = apiClient else {
            return .failure(HappyClawAPIError.unauthorized)
        }
        do {
            let items = try await client.fetchFiles(
                workspaceJid: workspaceJid,
                sessionId: sessionId,
                subpath: subpath
            )
            // The workspace browser sheet keeps its own listing. Writing this
            // root listing into `filesByWorkspace` replaced the inspector's
            // current directory with the root while its path stayed put.
            return .success(items)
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

    func openWorkspaceDirectoryOnHost(
        workspaceJid: String,
        sessionId: String?,
        subpath: String = ""
    ) async {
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


}

/// `domainErrors` keys the platform hub loads itself. Loaders and the hub's error section share
/// these, so a renamed or new domain cannot drift out of the hub's filter.
public enum PlatformDomainKey {
    public static let workItems = "workItems"
    public static let inboxQuestions = "inboxQuestions"
    /// Errors shown on the platform hub, in display order.
    public static let overview = [workItems, inboxQuestions]
}
