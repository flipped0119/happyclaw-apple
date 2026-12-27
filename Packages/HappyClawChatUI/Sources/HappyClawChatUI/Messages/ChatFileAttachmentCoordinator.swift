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
public final class ChatFileAttachmentCoordinator {
    public enum DeliveryMode: Equatable, Sendable {
        case export(suggestedFilename: String)
        case quickLook
    }

    public struct Hooks {
        public var download: @MainActor (WorkspaceReviewTarget) async -> URL? = { _ in nil }
        public var isTargetCurrent: @MainActor (WorkspaceReviewTarget) -> Bool = { _ in true }
        public var errorMessage: @MainActor (String) -> String? = { _ in nil }
        public var showToast: @MainActor (String) -> Void = { _ in }
        public var currentSessionKey: @MainActor () -> String? = { nil }
        public var hasBlockingOverlay: @MainActor () -> Bool = { false }
        public var isTransitionBusy: @MainActor () -> Bool = { false }
        public var presentNativeShare: @MainActor (URL) -> HCSystemFileShare.PresentationResult = { _ in .unavailable }
        public var spawnDownloadTask: @MainActor (@escaping @MainActor () async -> Void) -> Task<Void, Never> = { op in
            Task { @MainActor in await op() }
        }
        public var now: @MainActor () -> Date = Date.init
        public var sleepStep: @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(50)) }

        public init(
            download: @escaping @MainActor (WorkspaceReviewTarget) async -> URL? = { _ in nil },
            isTargetCurrent: @escaping @MainActor (WorkspaceReviewTarget) -> Bool = { _ in true },
            errorMessage: @escaping @MainActor (String) -> String? = { _ in nil },
            showToast: @escaping @MainActor (String) -> Void = { _ in },
            currentSessionKey: @escaping @MainActor () -> String? = { nil },
            hasBlockingOverlay: @escaping @MainActor () -> Bool = { false },
            isTransitionBusy: @escaping @MainActor () -> Bool = { false },
            presentNativeShare: @escaping @MainActor (URL) -> HCSystemFileShare.PresentationResult = { _ in .unavailable },
            spawnDownloadTask: @escaping @MainActor (@escaping @MainActor () async -> Void) -> Task<Void, Never> = { op in
                Task { @MainActor in await op() }
            },
            now: @escaping @MainActor () -> Date = Date.init,
            sleepStep: @escaping @MainActor () async -> Void = { try? await Task.sleep(for: .milliseconds(50)) }
        ) {
            self.download = download
            self.isTargetCurrent = isTargetCurrent
            self.errorMessage = errorMessage
            self.showToast = showToast
            self.currentSessionKey = currentSessionKey
            self.hasBlockingOverlay = hasBlockingOverlay
            self.isTransitionBusy = isTransitionBusy
            self.presentNativeShare = presentNativeShare
            self.spawnDownloadTask = spawnDownloadTask
            self.now = now
            self.sleepStep = sleepStep
        }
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
        var intentSequence: UInt64
    }

    public private(set) var downloadingTargetIDs: Set<String> = []
    public private(set) var downloadedTargetIDs: Set<String> = []

    public var quickLookURL: URL?
    public var exportFile: HCExportableFile?
    public var isExportingFile = false

    @ObservationIgnored public var isVisible = true
    @ObservationIgnored public var cacheTTL: TimeInterval = 30
    @ObservationIgnored public var hooks = Hooks()

    public init() {}

    @ObservationIgnored private var cache: [String: CachedEntry] = [:]
    @ObservationIgnored private var activeDownloads: [String: ActiveDownload] = [:]
    @ObservationIgnored private var pendingPresentationTask: Task<Void, Never>?
    @ObservationIgnored private var pendingPresentationToken: UUID?
    @ObservationIgnored private var latestIntentSequence: UInt64 = 0

    public func isDownloading(_ targetID: String) -> Bool {
        downloadingTargetIDs.contains(targetID)
    }

    public func isDownloaded(_ targetID: String) -> Bool {
        downloadedTargetIDs.contains(targetID)
    }

    public func invalidate(targetID: String) {
        cache.removeValue(forKey: targetID)
        downloadedTargetIDs.remove(targetID)
    }

    public func handleDisappear() {
        isVisible = false
        cancelPendingPresentation()
    }

    public func handleSessionChange() {
        cancelPendingPresentation()
    }

    public func resetAll() {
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

    public func handleExportCompletion(_ result: Result<URL, Error>) {
        if case .failure(let error) = result, !HCFileExportError.isUserCancellation(error) {
            hooks.showToast("保存文件失败")
        }
    }

    @discardableResult
    public func requestFile(target: WorkspaceReviewTarget, mode: DeliveryMode) -> Task<Void, Never>? {
        latestIntentSequence &+= 1
        let requestSequence = latestIntentSequence
        let originSessionKey = hooks.currentSessionKey()
        if let entry = cache[target.id],
           hooks.now().timeIntervalSince(entry.cachedAt) <= cacheTTL,
           FileManager.default.fileExists(atPath: entry.url.path) {
            return scheduleDelivery(
                url: entry.url,
                target: target,
                originSessionKey: originSessionKey,
                mode: mode,
                intentSequence: requestSequence
            )
        }

        // Expired or missing on disk: evict stale cache entry before fetching fresh bytes.
        cache.removeValue(forKey: target.id)
        downloadedTargetIDs.remove(target.id)

        // Deduplicate concurrent requests for the same target while honoring the latest requested mode.
        if var existing = activeDownloads[target.id] {
            existing.mode = mode
            existing.originSessionKey = originSessionKey
            existing.intentSequence = requestSequence
            activeDownloads[target.id] = existing
            return existing.task
        }

        let downloadToken = UUID()
        downloadingTargetIDs.insert(target.id)

        let task = hooks.spawnDownloadTask { [weak self] in
            guard let self else { return }
            let url = await self.hooks.download(target)
            let owned = self.activeDownloads[target.id]?.token == downloadToken
            let finalMode = self.activeDownloads[target.id]?.mode ?? mode
            let finalOriginSession = self.activeDownloads[target.id]?.originSessionKey ?? originSessionKey
            let finalSequence = self.activeDownloads[target.id]?.intentSequence ?? requestSequence
            if owned {
                self.activeDownloads.removeValue(forKey: target.id)
                self.downloadingTargetIDs.remove(target.id)
            }
            guard owned, self.hooks.isTargetCurrent(target), !Task.isCancelled else { return }
            guard let url else {
                if self.isVisible, self.hooks.currentSessionKey() == finalOriginSession {
                    HCHaptics.error()
                    self.hooks.showToast(self.hooks.errorMessage(target.id) ?? "文件下载失败")
                }
                return
            }
            self.cache[target.id] = CachedEntry(url: url, cachedAt: self.hooks.now())
            self.downloadedTargetIDs.insert(target.id)
            // Only present if the user has not subsequently requested a different file.
            guard finalSequence == self.latestIntentSequence else { return }
            _ = self.scheduleDelivery(
                url: url,
                target: target,
                originSessionKey: finalOriginSession,
                mode: finalMode,
                intentSequence: finalSequence
            )
        }
        activeDownloads[target.id] = ActiveDownload(
            token: downloadToken,
            task: task,
            mode: mode,
            originSessionKey: originSessionKey,
            intentSequence: requestSequence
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
        mode: DeliveryMode,
        intentSequence: UInt64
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
                  intentSequence == latestIntentSequence,
                  canPresent(target: target, originSessionKey: originSessionKey) else {
                return
            }

            switch mode {
            case .quickLook:
                if quickLookURL == url {
                    quickLookURL = nil
                    await Task.yield()
                    guard pendingPresentationToken == token,
                          intentSequence == latestIntentSequence,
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
    @Entry public var chatFileAttachmentCoordinator: ChatFileAttachmentCoordinator? = nil
}
