import Foundation
import HappyClawChatUI
import HappyClawKit

@MainActor
extension AppStore {
    public func reviewTarget(path: String = "") -> WorkspaceReviewTarget? {
        WorkspaceReviewCoordinator.reviewTarget(store: self, path: path)
    }

    func reviewIsCurrent(_ target: WorkspaceReviewTarget) -> Bool {
        WorkspaceReviewCoordinator.reviewIsCurrent(store: self, target)
    }

    func reviewRequest<T: Sendable>(_ target: WorkspaceReviewTarget, operation: () async throws -> T) async -> T? {
        await WorkspaceReviewCoordinator.reviewRequest(store: self, target, operation: operation)
    }

    public func readReviewText(_ target: WorkspaceReviewTarget) async -> String? {
        await WorkspaceReviewCoordinator.readReviewText(store: self, target)
    }

    public func downloadReviewFile(_ target: WorkspaceReviewTarget) async -> URL? {
        await WorkspaceReviewCoordinator.downloadReviewFile(store: self, target)
    }

    public func saveReviewText(_ target: WorkspaceReviewTarget, original: String, draft: String) async -> Bool {
        await WorkspaceReviewCoordinator.saveReviewText(store: self, target, original: original, draft: draft)
    }

    public func deleteReviewFile(_ target: WorkspaceReviewTarget) async -> Bool {
        await WorkspaceReviewCoordinator.deleteReviewFile(store: self, target)
    }

    public func createReviewDirectory(_ target: WorkspaceReviewTarget, name: String) async -> Bool {
        await WorkspaceReviewCoordinator.createReviewDirectory(store: self, target, name: name)
    }

    public func readGitStatus(_ target: WorkspaceReviewTarget, scope: String) async -> GitReviewStatus? {
        await WorkspaceReviewCoordinator.readGitStatus(store: self, target, scope: scope)
    }

    public func readGitDiff(_ target: WorkspaceReviewTarget, file: GitReviewFile, scope: String) async -> GitReviewDiff? {
        await WorkspaceReviewCoordinator.readGitDiff(store: self, target, file: file, scope: scope)
    }

    var reviewBrowserURL: URL? {
        WorkspaceReviewCoordinator.reviewBrowserURL(store: self)
    }

    public func setPendingBadgeEnabled(_ enabled: Bool) async {
        await WorkspaceReviewCoordinator.setPendingBadgeEnabled(store: self, enabled)
    }

    func schedulePendingBadgeRefresh() {
        WorkspaceReviewCoordinator.schedulePendingBadgeRefresh(store: self)
    }
}
