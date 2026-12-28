import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawKit
import HappyClawSession

@MainActor
enum WorkspaceReviewCoordinator {
    private static func isGenerationActive(_ generation: UUID, in store: AppStore) -> Bool {
        generation == store.loginGeneration && !store.taskScope.isClosed && !Task.isCancelled
    }

    static func reviewTarget(store: AppStore, path: String = "") -> WorkspaceReviewTarget? {
        guard let workspaceJid = store.selectedWorkspaceJid, let sessionId = store.selectedSessionId else { return nil }
        return WorkspaceReviewTarget(
            generation: store.loginGeneration, workspaceJid: workspaceJid,
            sessionId: sessionId, path: path, userEpoch: store.sharedData.messageCacheUserEpoch
        )
    }

    static func reviewIsCurrent(store: AppStore, _ target: WorkspaceReviewTarget) -> Bool {
        isGenerationActive(target.generation, in: store)
            && store.sharedData.messageCacheUserEpoch == target.userEpoch
    }

    static func reviewRequest<T: Sendable>(store: AppStore, _ target: WorkspaceReviewTarget, operation: () async throws -> T) async -> T? {
        guard reviewIsCurrent(store: store, target) else { return nil }
        do {
            let result = try await operation()
            guard reviewIsCurrent(store: store, target) else { return nil }
            store.domainErrors[target.id] = nil
            return result
        } catch {
            guard reviewIsCurrent(store: store, target) else { return nil }
            if let apiErr = error as? HappyClawAPIError, apiErr.knownCode == .conflict || apiErr.statusCode == 409 {
                store.domainErrors[target.id] = "文件已被其他会话修改。草稿已保留，请重新加载后合并。"
            } else { store.domainErrors[target.id] = WorkspaceFileErrorText.message(for: error) }
            return nil
        }
    }

    static func readReviewText(store: AppStore, _ target: WorkspaceReviewTarget) async -> String? {
        guard reviewIsCurrent(store: store, target) else { return nil }
        guard let client = store.apiClient else { store.domainErrors[target.id] = "尚未连接服务器"; return nil }
        return await reviewRequest(store: store, target) {
            if WorkspaceFileKind.isEditable(target.path) {
                let result = try await client.fetchFileContent(workspaceJid: target.workspaceJid, sessionId: target.sessionId, path: target.path)
                guard result.content.utf8.count <= 512 * 1024 else {
                    throw HappyClawAPIError.decodingError("文本超过 512 KB 预览/编辑上限，请下载后查看")
                }
                return result.content
            }
            let data = try await client.downloadWorkspaceFile(workspaceJid: target.workspaceJid, sessionId: target.sessionId, path: target.path)
            guard data.count <= 512 * 1024, let text = String(data: data, encoding: .utf8) else {
                throw HappyClawAPIError.decodingError("文件过大或不是 UTF-8 文本，请下载后查看")
            }
            return text
        }
    }

    static func downloadReviewFile(store: AppStore, _ target: WorkspaceReviewTarget) async -> URL? {
        guard reviewIsCurrent(store: store, target) else { return nil }
        return await reviewRequest(store: store, target) {
            guard let client = store.apiClient else { throw HappyClawAPIError.unauthorized }
            let data = try await client.downloadWorkspaceFile(workspaceJid: target.workspaceJid, sessionId: target.sessionId, path: target.path)
            guard reviewIsCurrent(store: store, target) else { throw CancellationError() }
            let name = target.downloadFileName
            return try await OffMainWork.run(priority: .userInitiated) {
                try ShareFiles.write(data, name: name)
            }
        }
    }

    static func saveReviewText(store: AppStore, _ target: WorkspaceReviewTarget, original: String, draft: String) async -> Bool {
        guard target.attachmentRef == nil else { return false }
        guard reviewIsCurrent(store: store, target), !store.workflowBusyKeys.contains(target.id) else { return false }
        guard draft.utf8.count <= 512 * 1024 else { store.domainErrors[target.id] = "编辑内容不能超过 512 KB"; return false }
        guard let client = store.apiClient else { store.domainErrors[target.id] = "尚未连接服务器"; return false }
        store.workflowBusyKeys.insert(target.id)
        defer { if store.loginGeneration == target.generation { store.workflowBusyKeys.remove(target.id) } }
        let result: Bool? = await reviewRequest(store: store, target) {
            // The backend has no atomic revision/If-Match contract. Compare fresh content first.
            let latest = try await client.fetchFileContent(workspaceJid: target.workspaceJid, sessionId: target.sessionId, path: target.path)
            guard reviewIsCurrent(store: store, target) else { return false }
            guard latest.content == original else { throw HappyClawAPIError.serverError(status: 409, message: "文件已改变", code: nil) }
            try await client.saveFileContent(workspaceJid: target.workspaceJid, sessionId: target.sessionId, path: target.path, content: draft)
            return true
        }
        return result == true
    }

    static func deleteReviewFile(store: AppStore, _ target: WorkspaceReviewTarget) async -> Bool {
        await mutateReviewDirectory(store: store, target, name: nil)
    }

    static func createReviewDirectory(store: AppStore, _ target: WorkspaceReviewTarget, name: String) async -> Bool {
        guard WorkspacePath.validDirectoryName(name) else { store.domainErrors[target.id] = "请输入有效目录名，不能包含路径分隔符或 .."; return false }
        return await mutateReviewDirectory(store: store, target, name: name)
    }

    private static func mutateReviewDirectory(store: AppStore, _ target: WorkspaceReviewTarget, name: String?) async -> Bool {
        guard target.attachmentRef == nil else { return false }
        guard reviewIsCurrent(store: store, target), !store.workflowBusyKeys.contains(target.id) else { return false }
        guard let client = store.apiClient else { store.domainErrors[target.id] = "尚未连接服务器"; return false }
        store.workflowBusyKeys.insert(target.id)
        defer { if store.loginGeneration == target.generation { store.workflowBusyKeys.remove(target.id) } }
        let result: Bool? = await reviewRequest(store: store, target) {
            if let name { try await client.createWorkspaceDirectory(workspaceJid: target.workspaceJid, sessionId: target.sessionId, parent: target.path, name: name) }
            else { try await client.deleteWorkspaceFile(workspaceJid: target.workspaceJid, sessionId: target.sessionId, path: target.path) }
            return true
        }
        guard result == true, reviewIsCurrent(store: store, target) else { return false }
        if store.selectedWorkspaceJid == target.workspaceJid, store.selectedSessionId == target.sessionId {
            await store.browseWorkspaceFiles(subpath: store.currentFilesSubpath(for: target.workspaceJid))
        }
        return reviewIsCurrent(store: store, target)
    }

    static func readGitStatus(store: AppStore, _ target: WorkspaceReviewTarget, scope: String) async -> GitReviewStatus? {
        guard reviewIsCurrent(store: store, target) else { return nil }
        guard let client = store.apiClient else { store.domainErrors[target.id] = "尚未连接服务器"; return nil }
        return await reviewRequest(store: store, target) { try await client.fetchGitStatus(workspaceJid: target.workspaceJid, sessionId: target.sessionId, scope: scope) }
    }

    static func readGitDiff(store: AppStore, _ target: WorkspaceReviewTarget, file: GitReviewFile, scope: String) async -> GitReviewDiff? {
        guard reviewIsCurrent(store: store, target) else { return nil }
        guard let client = store.apiClient else { store.domainErrors[target.id] = "尚未连接服务器"; return nil }
        return await reviewRequest(store: store, target) { try await client.fetchGitDiff(workspaceJid: target.workspaceJid, sessionId: target.sessionId, file: file, scope: scope) }
    }

    static func reviewBrowserURL(store: AppStore) -> URL? {
        guard let url = URL(string: store.serverURLString), ["http", "https"].contains(url.scheme) else { return nil }
        let folder = store.workspaces.first { $0.jid == store.selectedWorkspaceJid }?.folder
        var result = url.appendingPathComponent("chat")
        if let folder { result.appendPathComponent(folder) }
        guard var components = URLComponents(url: result, resolvingAgainstBaseURL: false) else { return result }
        if let selectedSessionId = store.selectedSessionId { components.queryItems = [URLQueryItem(name: "agent", value: selectedSessionId)] }
        return components.url
    }

    static func setPendingBadgeEnabled(store: AppStore, _ enabled: Bool) async {
        let generation = store.loginGeneration
        let request = UUID()
        store.badgePreferenceRequest = request
        store.domainErrors["badge"] = nil
        if !enabled {
            store.pendingBadgeEnabled = false
            store.sharedData.pushController?.preferencesChanged()
            store.requestingBadgePermission = false
            store.userDefaults.set(false, forKey: "happyclaw.pending_badge_enabled.v1")
            store.badgeRequestedCount = nil
            store.updateLocalBadge(count: 0)
            return
        }
        store.requestingBadgePermission = true
        defer { if store.loginGeneration == generation, store.badgePreferenceRequest == request { store.requestingBadgePermission = false } }
        do {
            let granted = try await store.badgeAuthorization.requestBadgePermission()
            guard isGenerationActive(generation, in: store), store.badgePreferenceRequest == request else { return }
            store.pendingBadgeEnabled = granted
            store.sharedData.pushController?.preferencesChanged()
            store.userDefaults.set(granted, forKey: "happyclaw.pending_badge_enabled.v1")
            if !granted { store.domainErrors["badge"] = "角标权限未开启，请前往系统设置，允许 HappyClaw 显示标记。" }
            store.badgeRequestedCount = nil
            store.updateLocalBadge(count: granted ? store.pendingInboxCount : 0)
        } catch {
            guard isGenerationActive(generation, in: store), store.badgePreferenceRequest == request else { return }
            store.domainErrors["badge"] = "请求角标权限失败：\(error.localizedDescription)"
        }
    }

    /// At most one O(messages) inbox scan per second during stream bursts.
    static func schedulePendingBadgeRefresh(store: AppStore) {
        guard store.pendingBadgeEnabled, store.pendingBadgeScanTask == nil else { return }
        let generation = store.loginGeneration
        store.pendingBadgeScanTask = Task { @MainActor [weak store] in
            try? await Task.sleep(for: .seconds(1))
            guard let store, isGenerationActive(generation, in: store) else { return }
            store.pendingBadgeScanTask = nil
            store.updateLocalBadge(count: store.pendingInboxCount)
        }
    }
}
