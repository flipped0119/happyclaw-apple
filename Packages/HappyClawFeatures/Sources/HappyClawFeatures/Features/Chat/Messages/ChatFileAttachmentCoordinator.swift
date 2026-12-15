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

    private struct ActiveDownload {
        let token: UUID
        let task: Task<Void, Never>
        var mode: DeliveryMode
        var originSessionKey: String?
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
    @ObservationIgnored private var activeDownloads: [String: ActiveDownload] = [:]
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
        for active in activeDownloads.values { active.task.cancel() }
        activeDownloads.removeAll()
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
                mode: mode
            )
        }

        // Expired or missing on disk: evict stale cache entry before fetching fresh bytes.
        cache.removeValue(forKey: target.id)
        downloadedTargetIDs.remove(target.id)

        // Deduplicate concurrent requests for the same target while honoring the latest requested mode.
        if var existing = activeDownloads[target.id] {
            existing.mode = mode
            existing.originSessionKey = originSessionKey
            activeDownloads[target.id] = existing
            return existing.task
        }

        let downloadToken = UUID()
        downloadingTargetIDs.insert(target.id)

        let task = Task { @MainActor in
            let url = await hooks.download(target)
            let owned = activeDownloads[target.id]?.token == downloadToken
            let finalMode = activeDownloads[target.id]?.mode ?? mode
            let finalOriginSession = activeDownloads[target.id]?.originSessionKey ?? originSessionKey
            if owned {
                activeDownloads.removeValue(forKey: target.id)
                downloadingTargetIDs.remove(target.id)
            }
            guard owned, hooks.isTargetCurrent(target), !Task.isCancelled else { return }
            guard let url else {
                if isVisible, hooks.currentSessionKey() == finalOriginSession {
                    HCHaptics.error()
                    hooks.showToast(hooks.errorMessage(target.id) ?? "文件下载失败")
                }
                return
            }
            cache[target.id] = CachedEntry(url: url, cachedAt: hooks.now())
            downloadedTargetIDs.insert(target.id)
            _ = scheduleDelivery(
                url: url,
                target: target,
                originSessionKey: finalOriginSession,
                mode: finalMode
            )
        }
        activeDownloads[target.id] = ActiveDownload(
            token: downloadToken,
            task: task,
            mode: mode,
            originSessionKey: originSessionKey
        )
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
        mode: DeliveryMode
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
                  canPresent(target: target, originSessionKey: originSessionKey) else {
                return
            }

            switch mode {
            case .quickLook:
                if quickLookURL == url {
                    quickLookURL = nil
                    await Task.yield()
                    guard pendingPresentationToken == token,
                          canPresent(target: target, originSessionKey: originSessionKey) else {
                        return
                    }
                }
                HCHaptics.success()
                quickLookURL = url
            case .export(let suggestedFilename):
                // Clear any stale or floating QuickLook URL before handing off to share/export.
                if quickLookURL != nil { quickLookURL = nil }
                switch hooks.presentNativeShare(url) {
                case .presented:
                    HCHaptics.success()
                    return
                case .busyTransitioning:
                    hooks.showToast("当前页面正在切换，请稍后再试")
                    return
                case .unavailable:
                    HCHaptics.success()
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
        originSessionKey: String?
    ) -> Bool {
        guard !Task.isCancelled,
              isVisible,
              hooks.isTargetCurrent(target),
              hooks.currentSessionKey() == originSessionKey,
              !hooks.hasBlockingOverlay(),
              !isExportingFile else {
            return false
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
