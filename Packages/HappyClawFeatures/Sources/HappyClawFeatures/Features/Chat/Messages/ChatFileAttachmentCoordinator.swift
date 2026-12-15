import Foundation
import Observation
import SwiftUI
import HappyClawDesignSystem
import HappyClawKit

/// List-scoped `@Observable` coordinator for `send_file` downloads, short-lived disk cache,
/// QuickLook, and native share/export delivery.
///
/// Injected once into the environment as a reference type so hosted list cells (`UICollectionView`
/// `UIHostingConfiguration` on iOS and `NSTableView` `NSHostingView` on macOS) observe per-target
/// loading state directly without mutating `ChatRowEnvironmentFingerprint` or reconfiguring the list.
@MainActor
@Observable
final class ChatFileAttachmentCoordinator {
    enum DeliveryMode: Equatable, Sendable {
        case export(suggestedFilename: String)
        case quickLook
    }

    struct Hooks {
        var download: @MainActor (WorkspaceReviewTarget) async -> URL? = { _ in nil }
        var isTargetCurrent: @MainActor (WorkspaceReviewTarget) -> Bool = { _ in true }
        var errorMessage: @MainActor (String) -> String? = { _ in nil }
        var showToast: @MainActor (String) -> Void = { _ in }
        var currentSessionKey: @MainActor () -> String? = { nil }
        var hasBlockingOverlay: @MainActor () -> Bool = { false }
        var isTransitionBusy: @MainActor () -> Bool = { false }
        var presentNativeShare: @MainActor (URL) -> HCSystemFileShare.PresentationResult = { _ in .unavailable }
        var now: @MainActor () -> Date = Date.init
        var sleepStep: @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(50)) }
    }

    private struct CachedEntry {
        let url: URL
        let cachedAt: Date
    }

    private(set) var downloadingTargetIDs: Set<String> = []
    private(set) var downloadedTargetIDs: Set<String> = []

    var quickLookURL: URL?
    var exportFile: HCExportableFile?
    var isExportingFile = false

    @ObservationIgnored var isVisible = true
    @ObservationIgnored var cacheTTL: TimeInterval = 30
    @ObservationIgnored var hooks = Hooks()

    @ObservationIgnored private var cache: [String: CachedEntry] = [:]
    @ObservationIgnored private var activeDownloadTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingPresentationTask: Task<Void, Never>?
    @ObservationIgnored private var pendingPresentationToken: UUID?

    func isDownloading(_ targetID: String) -> Bool {
        downloadingTargetIDs.contains(targetID)
    }

    func isDownloaded(_ targetID: String) -> Bool {
        downloadedTargetIDs.contains(targetID)
    }

    func invalidate(targetID: String) {
        cache.removeValue(forKey: targetID)
        downloadedTargetIDs.remove(targetID)
    }

    func handleDisappear() {
        isVisible = false
        cancelPendingPresentation()
    }

    func handleSessionChange() {
        cancelPendingPresentation()
    }

    func resetAll() {
        quickLookURL = nil
        exportFile = nil
        isExportingFile = false
        cancelPendingPresentation()
        for task in activeDownloadTasks.values { task.cancel() }
        activeDownloadTasks.removeAll()
        downloadingTargetIDs.removeAll()
        downloadedTargetIDs.removeAll()
        cache.removeAll()
    }

    func handleExportCompletion(_ result: Result<URL, Error>) {
        if case .failure(let error) = result, !HCFileExportError.isUserCancellation(error) {
            hooks.showToast("保存文件失败")
        }
    }

    @discardableResult
    func requestFile(target: WorkspaceReviewTarget, mode: DeliveryMode) -> Task<Void, Never>? {
        let originSessionKey = hooks.currentSessionKey()
        if let entry = cache[target.id],
           hooks.now().timeIntervalSince(entry.cachedAt) <= cacheTTL,
           FileManager.default.fileExists(atPath: entry.url.path) {
            return scheduleDelivery(
                url: entry.url,
                target: target,
                originSessionKey: originSessionKey,
                mode: mode,
                allowResetSameQuickLook: true
            )
        }

        // Expired or missing on disk: evict stale cache entry before fetching fresh bytes.
        cache.removeValue(forKey: target.id)
        downloadedTargetIDs.remove(target.id)

        guard !downloadingTargetIDs.contains(target.id) else { return activeDownloadTasks[target.id] }
        downloadingTargetIDs.insert(target.id)

        let task = Task { @MainActor in
            let url = await hooks.download(target)
            activeDownloadTasks.removeValue(forKey: target.id)
            downloadingTargetIDs.remove(target.id)
            guard hooks.isTargetCurrent(target), !Task.isCancelled else { return }
            guard let url else {
                HCHaptics.error()
                hooks.showToast(hooks.errorMessage(target.id) ?? "文件下载失败")
                return
            }
            cache[target.id] = CachedEntry(url: url, cachedAt: hooks.now())
            downloadedTargetIDs.insert(target.id)
            HCHaptics.success()
            _ = scheduleDelivery(
                url: url,
                target: target,
                originSessionKey: originSessionKey,
                mode: mode,
                allowResetSameQuickLook: false
            )
        }
        activeDownloadTasks[target.id] = task
        return task
    }

    private func cancelPendingPresentation() {
        pendingPresentationTask?.cancel()
        pendingPresentationTask = nil
        pendingPresentationToken = nil
    }

    @discardableResult
    private func scheduleDelivery(
        url: URL,
        target: WorkspaceReviewTarget,
        originSessionKey: String?,
        mode: DeliveryMode,
        allowResetSameQuickLook: Bool
    ) -> Task<Void, Never> {
        let token = UUID()
        pendingPresentationTask?.cancel()
        pendingPresentationToken = token

        let task = Task { @MainActor in
            defer {
                if pendingPresentationToken == token {
                    pendingPresentationTask = nil
                    pendingPresentationToken = nil
                }
            }
            await waitUntilTransitionIdle()
            guard pendingPresentationToken == token,
                  canPresent(target: target, originSessionKey: originSessionKey, allowResetSameQuickLook: allowResetSameQuickLook, candidateQuickLookURL: url) else {
                return
            }

            switch mode {
            case .quickLook:
                if quickLookURL == url {
                    quickLookURL = nil
                    await Task.yield()
                    guard pendingPresentationToken == token,
                          canPresent(target: target, originSessionKey: originSessionKey, allowResetSameQuickLook: false, candidateQuickLookURL: url) else {
                        return
                    }
                }
                quickLookURL = url
            case .export(let suggestedFilename):
                switch hooks.presentNativeShare(url) {
                case .presented:
                    return
                case .busyTransitioning:
                    hooks.showToast("当前页面正在切换，请稍后再试")
                    return
                case .unavailable:
                    exportFile = HCExportableFile(url: url, filename: suggestedFilename)
                    isExportingFile = true
                }
            }
        }
        pendingPresentationTask = task
        return task
    }

    private func canPresent(
        target: WorkspaceReviewTarget,
        originSessionKey: String?,
        allowResetSameQuickLook: Bool,
        candidateQuickLookURL: URL
    ) -> Bool {
        guard !Task.isCancelled,
              isVisible,
              hooks.isTargetCurrent(target),
              hooks.currentSessionKey() == originSessionKey,
              !hooks.hasBlockingOverlay(),
              !isExportingFile else {
            return false
        }
        if let activeQuickLook = quickLookURL {
            return allowResetSameQuickLook && activeQuickLook == candidateQuickLookURL
        }
        return true
    }

    private func waitUntilTransitionIdle() async {
        for _ in 0..<12 {
            guard hooks.isTransitionBusy() else { return }
            await hooks.sleepStep()
            if Task.isCancelled { return }
        }
    }
}

extension EnvironmentValues {
    /// Reference-type coordinator observed directly by file attachment cards inside hosted list cells.
    @Entry var chatFileAttachmentCoordinator: ChatFileAttachmentCoordinator? = nil
}
