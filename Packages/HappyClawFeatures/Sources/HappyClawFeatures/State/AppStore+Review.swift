import Foundation
import HappyClawCore
import HappyClawKit

/// Immutable checkout and identity captured when opening a preview/review.
public struct WorkspaceReviewTarget: Identifiable, Sendable, Equatable {
    public var id: String { "\(generation)/\(workspaceJid)/\(sessionId ?? "")/\(path)" }
    public let generation: UUID
    public let workspaceJid: String
    public let sessionId: String?
    public let path: String
}

@MainActor
extension AppStore {
    public func reviewTarget(path: String = "") -> WorkspaceReviewTarget? {
        guard let workspaceJid = selectedWorkspaceJid, let sessionId = selectedSessionId else { return nil }
        return WorkspaceReviewTarget(generation: loginGeneration, workspaceJid: workspaceJid, sessionId: sessionId, path: path)
    }
    func reviewIsCurrent(_ target: WorkspaceReviewTarget) -> Bool { isCurrentGeneration(target.generation) }
    func reviewRequest<T: Sendable>(_ target: WorkspaceReviewTarget, operation: () async throws -> T) async -> T? {
        guard reviewIsCurrent(target) else { return nil }
        do {
            let result = try await operation()
            guard reviewIsCurrent(target) else { return nil }
            domainErrors[target.id] = nil
            return result
        } catch {
            guard reviewIsCurrent(target) else { return nil }
            if let apiErr = error as? HappyClawAPIError, apiErr.knownCode == .conflict || apiErr.statusCode == 409 {
                domainErrors[target.id] = "文件已被其他会话修改。草稿已保留，请重新加载后合并。"
            } else { domainErrors[target.id] = error.localizedDescription }
            return nil
        }
    }
    public func readReviewText(_ target: WorkspaceReviewTarget) async -> String? {
        guard reviewIsCurrent(target) else { return nil }
        if isDemoMode { return HappyClawFixtures.reviewText(path: target.path) }
        guard let client = apiClient else { domainErrors[target.id] = "尚未连接服务器"; return nil }
        return await reviewRequest(target) {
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
    public func downloadReviewFile(_ target: WorkspaceReviewTarget) async -> URL? {
        guard reviewIsCurrent(target) else { return nil }
        if isDemoMode, WorkspaceFileKind.classify(target.path) != .text, WorkspaceFileKind.classify(target.path) != .markdown {
            domainErrors[target.id] = "演示模式仅提供文本文件预览与分享"; return nil
        }
        return await reviewRequest(target) {
            let data: Data
            if isDemoMode { data = Data(HappyClawFixtures.reviewText(path: target.path).utf8) }
            else if let client = apiClient { data = try await client.downloadWorkspaceFile(workspaceJid: target.workspaceJid, sessionId: target.sessionId, path: target.path) }
            else { throw HappyClawAPIError.unauthorized }
            guard reviewIsCurrent(target) else { throw CancellationError() }
            let name = (target.path as NSString).lastPathComponent
            return try await Task.detached(priority: .userInitiated) {
                try ShareFiles.write(data, name: name.isEmpty ? "file" : name)
            }.value
        }
    }
    public func saveReviewText(_ target: WorkspaceReviewTarget, original: String, draft: String) async -> Bool {
        guard reviewIsCurrent(target), !workflowBusyKeys.contains(target.id) else { return false }
        guard draft.utf8.count <= 512 * 1024 else { domainErrors[target.id] = "编辑内容不能超过 512 KB"; return false }
        guard !isDemoMode else { domainErrors[target.id] = "演示文件为只读，可下载分享"; return false }
        guard let client = apiClient else { domainErrors[target.id] = "尚未连接服务器"; return false }
        workflowBusyKeys.insert(target.id)
        defer { if loginGeneration == target.generation { workflowBusyKeys.remove(target.id) } }
        let result: Bool? = await reviewRequest(target) {
            // The backend has no atomic revision/If-Match contract. Compare fresh content first.
            let latest = try await client.fetchFileContent(workspaceJid: target.workspaceJid, sessionId: target.sessionId, path: target.path)
            guard reviewIsCurrent(target) else { return false }
            guard latest.content == original else { throw HappyClawAPIError.serverError(status: 409, message: "文件已改变", code: nil) }
            try await client.saveFileContent(workspaceJid: target.workspaceJid, sessionId: target.sessionId, path: target.path, content: draft)
            return true
        }
        return result == true
    }
    public func deleteReviewFile(_ target: WorkspaceReviewTarget) async -> Bool {
        await mutateReviewDirectory(target, name: nil)
    }
    public func createReviewDirectory(_ target: WorkspaceReviewTarget, name: String) async -> Bool {
        guard WorkspacePath.validDirectoryName(name) else { domainErrors[target.id] = "请输入有效目录名，不能包含路径分隔符或 .."; return false }
        return await mutateReviewDirectory(target, name: name)
    }
    private func mutateReviewDirectory(_ target: WorkspaceReviewTarget, name: String?) async -> Bool {
        guard reviewIsCurrent(target), !workflowBusyKeys.contains(target.id) else { return false }
        guard !isDemoMode else { domainErrors[target.id] = "演示模式不修改工作区文件"; return false }
        guard let client = apiClient else { domainErrors[target.id] = "尚未连接服务器"; return false }
        workflowBusyKeys.insert(target.id)
        defer { if loginGeneration == target.generation { workflowBusyKeys.remove(target.id) } }
        let result: Bool? = await reviewRequest(target) {
            if let name { try await client.createWorkspaceDirectory(workspaceJid: target.workspaceJid, sessionId: target.sessionId, parent: target.path, name: name) }
            else { try await client.deleteWorkspaceFile(workspaceJid: target.workspaceJid, sessionId: target.sessionId, path: target.path) }
            return true
        }
        guard result == true, reviewIsCurrent(target) else { return false }
        if selectedWorkspaceJid == target.workspaceJid, selectedSessionId == target.sessionId {
            await browseWorkspaceFiles(subpath: currentFilesSubpath(for: target.workspaceJid))
        }
        return reviewIsCurrent(target)
    }
    public func readGitStatus(_ target: WorkspaceReviewTarget, scope: String) async -> GitReviewStatus? {
        guard reviewIsCurrent(target) else { return nil }
        if isDemoMode { return HappyClawFixtures.gitReviewStatus }
        guard let client = apiClient else { domainErrors[target.id] = "尚未连接服务器"; return nil }
        return await reviewRequest(target) { try await client.fetchGitStatus(workspaceJid: target.workspaceJid, sessionId: target.sessionId, scope: scope) }
    }
    public func readGitDiff(_ target: WorkspaceReviewTarget, file: GitReviewFile, scope: String) async -> GitReviewDiff? {
        guard reviewIsCurrent(target) else { return nil }
        if isDemoMode { return HappyClawFixtures.gitReviewDiff }
        guard let client = apiClient else { domainErrors[target.id] = "尚未连接服务器"; return nil }
        return await reviewRequest(target) { try await client.fetchGitDiff(workspaceJid: target.workspaceJid, sessionId: target.sessionId, file: file, scope: scope) }
    }
}

extension AppStore {
    var reviewBrowserURL: URL? {
        guard !isDemoMode, let url = URL(string: serverURLString), ["http", "https"].contains(url.scheme) else { return nil }
        let folder = workspaces.first { $0.jid == selectedWorkspaceJid }?.folder
        var result = url.appendingPathComponent("chat")
        if let folder { result.appendPathComponent(folder) }
        guard var components = URLComponents(url: result, resolvingAgainstBaseURL: false) else { return result }
        if let selectedSessionId { components.queryItems = [URLQueryItem(name: "agent", value: selectedSessionId)] }
        return components.url
    }
}


extension AppStore {
    public func setPendingBadgeEnabled(_ enabled: Bool) async {
        let generation = loginGeneration
        let request = UUID(); badgePreferenceRequest = request
        domainErrors["badge"] = nil
        if !enabled {
            pendingBadgeEnabled = false
            requestingBadgePermission = false
            userDefaults.set(false, forKey: "happyclaw.pending_badge_enabled.v1")
            badgeRequestedCount = nil
            updateLocalBadge(count: 0)
            return
        }
        requestingBadgePermission = true
        defer { if loginGeneration == generation, badgePreferenceRequest == request { requestingBadgePermission = false } }
        do {
            let granted = try await badgeAuthorization.requestBadgePermission()
            guard isCurrentGeneration(generation), badgePreferenceRequest == request else { return }
            pendingBadgeEnabled = granted
            userDefaults.set(granted, forKey: "happyclaw.pending_badge_enabled.v1")
            if !granted { domainErrors["badge"] = "角标权限未开启，请前往系统设置，允许 HappyClaw 显示标记。" }
            badgeRequestedCount = nil
            updateLocalBadge(count: granted ? pendingInboxCount : 0)
        } catch {
            guard isCurrentGeneration(generation), badgePreferenceRequest == request else { return }
            domainErrors["badge"] = "请求角标权限失败：\(error.localizedDescription)"
        }
    }
}

extension AppStore {
    /// At most one O(messages) inbox scan per second during stream bursts.
    func schedulePendingBadgeRefresh() {
        guard pendingBadgeEnabled, pendingBadgeScanTask == nil else { return }
        let generation = loginGeneration
        pendingBadgeScanTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard let self, self.isCurrentGeneration(generation) else { return }
            self.pendingBadgeScanTask = nil
            self.updateLocalBadge(count: self.pendingInboxCount)
        }
    }
}
