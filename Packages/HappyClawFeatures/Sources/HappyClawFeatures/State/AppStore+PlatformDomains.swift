import Foundation
import HappyClawKit

@MainActor
extension AppStore {
    // MARK: - Platform Domains Sync

    public func loadPlatformOverviewIfNeeded() async {
        await PlatformDomainsCoordinator.loadPlatformOverviewIfNeeded(store: self)
    }

    public func refreshPlatformOverview() async {
        await PlatformDomainsCoordinator.refreshPlatformOverview(store: self)
    }

    public func loadAutomationsAndWorkItemsIfNeeded(force: Bool = false) async {
        await PlatformDomainsCoordinator.loadAutomationsAndWorkItemsIfNeeded(store: self, force: force)
    }

    public func loadChatSkillsIfNeeded() async {
        await PlatformDomainsCoordinator.loadChatSkillsIfNeeded(store: self)
    }

    public func showToast(_ text: String) {
        PlatformDomainsCoordinator.showToast(store: self, text)
    }

    // MARK: - Workspace Files & Host Working Directory Extensions (Reusing ReviewAPI & WorkflowAPI)

    func fetchWorkspaceFilesList(workspaceJid: String, sessionId: String?, subpath: String = "") async -> Result<[WorkspaceFileEntry], Error> {
        await PlatformDomainsCoordinator.fetchWorkspaceFilesList(store: self, workspaceJid: workspaceJid, sessionId: sessionId, subpath: subpath)
    }

    func uploadWorkspaceFileToDirectory(
        workspaceJid: String, sessionId: String?, subpath: String,
        filename: String, mimeType: String, data: Data
    ) async -> Result<[UploadedFileResult], Error> {
        await PlatformDomainsCoordinator.uploadWorkspaceFileToDirectory(
            store: self, workspaceJid: workspaceJid, sessionId: sessionId, subpath: subpath,
            filename: filename, mimeType: mimeType, data: data)
    }

    func openWorkspaceDirectoryOnHost(workspaceJid: String, sessionId: String?, subpath: String = "") async {
        await PlatformDomainsCoordinator.openWorkspaceDirectoryOnHost(store: self, workspaceJid: workspaceJid, sessionId: sessionId, subpath: subpath)
    }
}
