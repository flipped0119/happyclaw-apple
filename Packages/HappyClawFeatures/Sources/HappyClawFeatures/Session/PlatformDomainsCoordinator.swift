import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
import HappyClawSession

@MainActor
enum PlatformDomainsCoordinator {
    // MARK: - Platform Domains Sync

    /// 「设置」页只预热仍在原生 App 中展示的数据。
    static func loadPlatformOverviewIfNeeded(store: AppStore) async {
        await loadAutomationsAndWorkItemsIfNeeded(store: store)
    }

    private static let domainNames = [PlatformDomainKey.workItems: "工作项"]

    private static func isUnsupportedDomain(_ error: any Error) -> Bool {
        guard let apiErr = error as? HappyClawAPIError else { return false }
        if let known = apiErr.knownCode { return known.isMissingRouteCode }
        return apiErr.statusCode == 404 || apiErr.statusCode == 405
    }

    private static func recordDomainError(store: AppStore, _ error: any Error, key: String) {
        store.domainErrors[key] = isUnsupportedDomain(error) ? nil
            : "加载\(Self.domainNames[key] ?? "平台数据")失败：\(error.localizedDescription)"
    }

    /// Each endpoint owns its freshness and error; a successful sibling cannot hide a failure.
    private static func refreshDomain<Value: Sendable>(
        store: AppStore,
        _ key: String,
        ttl: TimeInterval,
        force: Bool,
        scope: AccountTaskScope,
        fetch: @escaping @Sendable () async throws -> Value,
        apply: @escaping @MainActor (Value) -> Void
    ) async {
        guard scope.isActive else { return }
        await store.refreshCoalescer.run(key: key, ttl: ttl, force: force) { [weak store] in
            guard let store, scope.isActive else { return false }
            do {
                let value = try await fetch()
                guard scope.isActive else { return false }
                apply(value)
                store.domainErrors[key] = nil
                return true
            } catch {
                guard scope.isActive else { return false }
                recordDomainError(store: store, error, key: key)
                // Missing optional endpoints count as completed refreshes,
                // avoiding repeated probes on older servers until the TTL expires.
                return isUnsupportedDomain(error)
            }
        }
    }

    static func refreshPlatformOverview(store: AppStore) async {
        let scope = store.taskScope
        guard store.apiClient != nil else { return }
        let busyRequest = store.beginBusy(\.isRefreshingDomain)
        defer { store.endBusy(\.isRefreshingDomain, request: busyRequest, scope: scope) }
        await loadAutomationsAndWorkItemsIfNeeded(store: store, force: true)
        guard scope.isActive else { return }
        let failed = [store.sharedData.automationsStore.overviewError.map { _ in "自动化" }, store.domainErrors[PlatformDomainKey.workItems].map { _ in "工作项" }].compactMap { $0 }
        if !failed.isEmpty { showToast(store: store, "部分平台数据加载失败：" + failed.joined(separator: "、")) }
    }

    static func loadAutomationsAndWorkItemsIfNeeded(store: AppStore, force: Bool = false) async {
        let scope = store.taskScope
        guard scope.isActive, let client = store.apiClient else { return }
        async let automations: Void = store.sharedData.automationsStore.loadOverview(access: AutomationAccess(store: store), force: force)
        async let workItems: Void = refreshDomain(store: store, PlatformDomainKey.workItems, ttl: 30, force: force, scope: scope, fetch: {
            try await client.fetchWorkItems()
        }, apply: { [weak store] value in
            guard let store else { return }
            store.sharedData.workItemsStore.applyOverview(value)
            store.loadedPlatformCounts.insert(.workItems)
            store.saveStateCacheIfChanged("work_items", value: store.sharedData.workItemsStore.items)
        })
        _ = await (automations, workItems)
    }

    static func loadChatSkillsIfNeeded(store: AppStore) async {
        let scope = store.taskScope
        guard scope.isActive, let client = store.apiClient else { return }
        await store.refreshCoalescer.run(key: "chat-skills", ttl: 45) { [weak store] in
            guard let store, scope.isActive else { return false }
            do {
                let loaded = try await client.fetchSkills()
                guard scope.isActive, store.apiClient === client else { return false }
                store.skills = loaded
                return true
            } catch {
                // 旧服务器可不提供技能列表；失败不写入平台管理页的错误状态。
                return scope.isActive && isUnsupportedDomain(error)
            }
        }
    }

    static func showToast(store: AppStore, _ text: String) {
        let scope = store.taskScope
        if text.contains("失败") || text.contains("错误") {
            HCHaptics.error()
        }
        store.platformToast = text
        store.taskScope.spawnKeyed("toast-dismiss") { [weak store] in
            try? await Task.sleep(for: .seconds(2.4))
            guard let store, scope.isActive else { return }
            if store.platformToast == text {
                store.platformToast = nil
            }
        }
    }

    // MARK: - Workspace Files & Host Working Directory Extensions (Reusing ReviewAPI & WorkflowAPI)

    static func fetchWorkspaceFilesList(
        store: AppStore,
        workspaceJid: String,
        sessionId: String?,
        subpath: String = ""
    ) async -> Result<[WorkspaceFileEntry], Error> {
        guard let client = store.apiClient else {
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

    static func uploadWorkspaceFileToDirectory(
        store: AppStore,
        workspaceJid: String,
        sessionId: String?,
        subpath: String,
        filename: String,
        mimeType: String,
        data: Data
    ) async -> Result<[UploadedFileResult], Error> {
        guard let client = store.apiClient else {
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
            showToast(store: store, "已上传 \(filename)")
            return .success(uploaded)
        } catch {
            return .failure(error)
        }
    }

    static func openWorkspaceDirectoryOnHost(
        store: AppStore,
        workspaceJid: String,
        sessionId: String?,
        subpath: String = ""
    ) async {
        guard let client = store.apiClient else { return }
        do {
            try await client.openWorkspaceDirectoryOnHost(
                workspaceJid: workspaceJid,
                sessionId: sessionId,
                subpath: subpath
            )
            showToast(store: store, "已在宿主机访达中打开目录")
        } catch {
            store.chatError = error.localizedDescription
        }
    }
}
