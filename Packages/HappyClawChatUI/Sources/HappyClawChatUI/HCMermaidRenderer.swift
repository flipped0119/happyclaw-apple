import CryptoKit
import Foundation
import HappyClawSession

// MARK: - Render Page Protocol (Injectable for Unit Tests)

@MainActor
public protocol HCMermaidRenderPage: AnyObject {
    var onTermination: (@MainActor () -> Void)? { get set }
    func load(_ complete: @escaping @MainActor (Result<Void, HCMermaidRenderer.Failure>) -> Void)
    func render(
        source: String,
        theme: HCMermaidTheme,
        maxWidth: CGFloat,
        fontSize: CGFloat,
        completion: @escaping @MainActor (Result<CGRect, HCMermaidRenderer.Failure>) -> Void
    )
    func snapshot(
        rect: CGRect,
        targetScale: CGFloat,
        completion: @escaping @MainActor (Result<HCMermaidRenderedDiagram, HCMermaidRenderer.Failure>) -> Void
    )
    func discard()
}

// MARK: - Offline Mermaid Rendering Engine

/// Single-instance offline Mermaid renderer backed by a zero-network `WKWebView` sandbox.
///
/// Key guarantees:
/// - Serial render queue: at most one diagram draws at a time on a single reused `WKWebView`.
/// - Concurrent deduplication: simultaneous requests for the same `(version, source, theme, maxWidth, fontSize, scale)`
///   coalesce into one `Job`.
/// - Cancellation safety: cancelling one waiter never disturbs sibling waiters; an unstarted queued job whose
///   waiters all cancel is dropped before touching WebKit. Every `CheckedContinuation` is resumed at most once.
/// - Timeout & crash recovery: each WebKit step is bounded by `timeout`; `webViewWebContentProcessDidTerminate`
///   discards the dead page and automatically rebuilds & retries once.
/// - Two-tier cache: bounded `NSCache` (40 MB) + off-main `Caches/mermaid-render/<sha256>.png`.
/// - Streaming guard: `renderIfReady(..., isStreaming: true)` skips rendering and caching completely.
@MainActor
public final class HCMermaidRenderer {
    public static let shared = HCMermaidRenderer()

    public struct Failure: Error, LocalizedError, Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case sourceError
            case timedOut
            case processTerminated
            case unavailable
        }

        public let kind: Kind
        public let message: String
        public let isRetryable: Bool

        public init(kind: Kind, message: String, isRetryable: Bool) {
            self.kind = kind
            self.message = message
            self.isRetryable = isRetryable
        }

        public var errorDescription: String? { message }

        public static func sourceError(_ message: String) -> Self {
            Self(kind: .sourceError, message: message, isRetryable: false)
        }

        public static var timedOut: Self {
            Self(kind: .timedOut, message: "图表渲染超时", isRetryable: true)
        }

        public static var processTerminated: Self {
            Self(kind: .processTerminated, message: "渲染进程意外终止", isRetryable: true)
        }

        public static var unavailable: Self {
            Self(kind: .unavailable, message: "图表渲染引擎暂不可用", isRetryable: true)
        }
    }

    /// Bumped whenever the bundled Mermaid script, template, or theming changes so stale PNGs are ignored.
    public nonisolated static let renderVersion = "1"
    public nonisolated static let defaultMaxWidth: CGFloat = 2048
    public nonisolated static let defaultFontSize: CGFloat = 14
    public nonisolated static let defaultRenderScale: CGFloat = 2.0
    public nonisolated static let defaultMemoryCostLimit = 40 * 1024 * 1024 // 40 MB
    public nonisolated static let maxSourceUTF8Bytes = 64 * 1024 // 64 KB safety cap

    private final class CacheEntry {
        let diagram: HCMermaidRenderedDiagram
        init(_ diagram: HCMermaidRenderedDiagram) { self.diagram = diagram }
    }

    private final class Job {
        let source: String
        let theme: HCMermaidTheme
        let maxWidth: CGFloat
        let fontSize: CGFloat
        let scale: CGFloat
        let epoch: UInt64
        var waiters: [UUID: CheckedContinuation<HCMermaidRenderedDiagram, Error>] = [:]

        init(source: String, theme: HCMermaidTheme, maxWidth: CGFloat, fontSize: CGFloat, scale: CGFloat, epoch: UInt64) {
            self.source = source
            self.theme = theme
            self.maxWidth = maxWidth
            self.fontSize = fontSize
            self.scale = scale
            self.epoch = epoch
        }
    }

    @MainActor
    private final class StepSettlement {
        var isSettled = false
    }

    @MainActor
    private final class WeakJobRef {
        weak var job: Job?
    }

    private let memoryCache: NSCache<NSString, CacheEntry>
    /// Non-retryable source/syntax errors cached by key so scrolling past broken syntax does not re-invoke WebKit.
    private let failureCache: NSCache<NSString, NSString>
    private let timeout: Duration
    private let cacheDirectory: URL
    private let makePage: () throws -> any HCMermaidRenderPage
    private let sleep: @Sendable (Duration) async throws -> Void

    private var webPage: (any HCMermaidRenderPage)?
    private var isPageLoaded = false
    private var pendingStep: (id: UUID, fail: @MainActor (Failure) -> Void)?
    private var jobs: [String: Job] = [:]
    private var waitingQueue: [String] = []
    private var isDrawing = false
    /// Monotonic epoch bumped on `clearAllCaches` so in-flight renders from a previous account never
    /// repopulate memory or disk caches after session teardown.
    private var cacheEpoch: UInt64 = 0
    /// Serial tail for all disk PNG writes and cache-directory wipes so clear/write ordering is strict.
    private var diskIOTail: Task<Void, Never>?
    private var diskIOToken: UInt64 = 0
    private var hasDiskCacheActivity = false
    /// Optional hook invoked whenever a new job enters `waitingQueue` (for deterministic tests).
    public var onJobQueued: (@MainActor (String) -> Void)?

    public init(
        timeout: Duration = .seconds(14),
        memoryCostLimit: Int = defaultMemoryCostLimit,
        cacheDirectory: URL = URL.cachesDirectory.appendingPathComponent("mermaid-render", isDirectory: true),
        makePage: @escaping () throws -> any HCMermaidRenderPage = { try WebKitMermaidRenderPage() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.timeout = timeout
        self.cacheDirectory = cacheDirectory
        self.makePage = makePage
        self.sleep = sleep
        let mem = NSCache<NSString, CacheEntry>()
        mem.totalCostLimit = memoryCostLimit
        mem.countLimit = 128
        self.memoryCache = mem
        let fail = NSCache<NSString, NSString>()
        fail.countLimit = 256
        self.failureCache = fail
    }

    public nonisolated static func cacheKey(
        source: String,
        theme: HCMermaidTheme,
        maxWidth: CGFloat = defaultMaxWidth,
        fontSize: CGFloat = defaultFontSize,
        scale: CGFloat = defaultRenderScale
    ) -> String {
        let safeWidth = maxWidth.isFinite ? min(max(maxWidth, 1), 16_384) : defaultMaxWidth
        let safeFont = fontSize.isFinite ? min(max(fontSize, 1), 256) : defaultFontSize
        let safeScale = scale.isFinite ? min(max(scale, 0.5), 16) : defaultRenderScale
        let clampedWidth = Int(safeWidth.rounded())
        let scaledFont = Int((safeFont * 10).rounded())
        let scaledDensity = Int((safeScale * 10).rounded())
        let payload = [
            renderVersion,
            source,
            theme.cacheSignature,
            String(clampedWidth),
            String(scaledFont),
            String(scaledDensity),
        ].joined(separator: "\n")
        let digest = SHA256.hash(data: Data(payload.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Synchronous memory-cache lookup for first-frame layout without skeleton flash.
    public func cachedDiagram(
        source: String,
        theme: HCMermaidTheme,
        maxWidth: CGFloat = defaultMaxWidth,
        fontSize: CGFloat = defaultFontSize,
        scale: CGFloat = defaultRenderScale
    ) -> HCMermaidRenderedDiagram? {
        let key = Self.cacheKey(source: source, theme: theme, maxWidth: maxWidth, fontSize: fontSize, scale: scale)
        return memoryCache.object(forKey: key as NSString)?.diagram
    }

    /// Synchronous non-retryable failure-cache lookup so recycled failed cards avoid a loading flash.
    public func cachedFailure(
        source: String,
        theme: HCMermaidTheme,
        maxWidth: CGFloat = defaultMaxWidth,
        fontSize: CGFloat = defaultFontSize,
        scale: CGFloat = defaultRenderScale
    ) -> Failure? {
        let key = Self.cacheKey(source: source, theme: theme, maxWidth: maxWidth, fontSize: fontSize, scale: scale)
        guard let message = failureCache.object(forKey: key as NSString) else { return nil }
        return .sourceError(message as String)
    }

    /// Streaming-safe entry point: skips rendering and caching while `isStreaming == true`.
    public func renderIfReady(
        source: String,
        isStreaming: Bool,
        theme: HCMermaidTheme,
        maxWidth: CGFloat = defaultMaxWidth,
        fontSize: CGFloat = defaultFontSize,
        scale: CGFloat = defaultRenderScale,
        cancellable: Bool = true,
        forceRetry: Bool = false
    ) async throws -> HCMermaidRenderedDiagram? {
        guard !isStreaming else { return nil }
        return try await render(
            source: source,
            theme: theme,
            maxWidth: maxWidth,
            fontSize: fontSize,
            scale: scale,
            cancellable: cancellable,
            forceRetry: forceRetry
        )
    }

    /// Renders a Mermaid source block into a bitmap, checking memory and off-main disk caches first.
    public func render(
        source: String,
        theme: HCMermaidTheme,
        maxWidth: CGFloat = defaultMaxWidth,
        fontSize: CGFloat = defaultFontSize,
        scale: CGFloat = defaultRenderScale,
        cancellable: Bool = true,
        forceRetry: Bool = false
    ) async throws -> HCMermaidRenderedDiagram {
        if cancellable { try Task.checkCancellation() }
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw Failure.sourceError("Mermaid 源码为空")
        }
        guard source.utf8.count <= Self.maxSourceUTF8Bytes else {
            throw Failure.sourceError("Mermaid 源码超过渲染上限，已切换为降级视图")
        }

        let key = Self.cacheKey(source: source, theme: theme, maxWidth: maxWidth, fontSize: fontSize, scale: scale)
        if forceRetry {
            failureCache.removeObject(forKey: key as NSString)
        }
        if let hit = memoryCache.object(forKey: key as NSString) {
            return hit.diagram
        }
        if !forceRetry, let cachedError = failureCache.object(forKey: key as NSString) {
            throw Failure.sourceError(cachedError as String)
        }

        let readEpoch = cacheEpoch
        let fileURL = cacheDirectory.appendingPathComponent("\(key).png", isDirectory: false)
        // Wait for any prior serialized disk wipe/write so reads never race a session-teardown wipe.
        await diskIOTail?.value
        if cancellable { try Task.checkCancellation() }
        guard readEpoch == cacheEpoch else { throw Failure.unavailable }
        let diskDiagram = await OffMainWork.run(priority: .userInitiated) {
            HCMermaidPNGCodec.decodePNG(at: fileURL, scale: scale)
        }
        if cancellable { try Task.checkCancellation() }
        guard readEpoch == cacheEpoch else { throw Failure.unavailable }
        if let diskDiagram {
            storeInMemory(diskDiagram, forKey: key)
            return diskDiagram
        }

        let waiterID = UUID()
        let jobRef = WeakJobRef()
        let diagram = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HCMermaidRenderedDiagram, Error>) in
                if cancellable && Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                // Re-check caches in case a concurrent render finished while disk decode was running.
                if let hit = memoryCache.object(forKey: key as NSString) {
                    continuation.resume(returning: hit.diagram)
                    return
                }
                if !forceRetry, let cachedError = failureCache.object(forKey: key as NSString) {
                    continuation.resume(throwing: Failure.sourceError(cachedError as String))
                    return
                }

                let job: Job
                var newlyQueued = false
                if let existing = jobs[key], existing.epoch == cacheEpoch {
                    job = existing
                } else {
                    job = Job(
                        source: source,
                        theme: theme,
                        maxWidth: maxWidth,
                        fontSize: fontSize,
                        scale: scale,
                        epoch: cacheEpoch
                    )
                    jobs[key] = job
                    waitingQueue.append(key)
                    newlyQueued = true
                }
                jobRef.job = job
                job.waiters[waiterID] = continuation
                if newlyQueued {
                    onJobQueued?(source)
                }
                drawNext()
            }
        } onCancel: {
            if cancellable {
                Task { @MainActor [weak self] in
                    self?.stopWaiting(waiterID, in: jobRef.job, forKey: key)
                }
            }
        }
        if cancellable { try Task.checkCancellation() }
        return diagram
    }

    /// Clears memory & failure caches, fences in-flight jobs via `cacheEpoch`, drains queued
    /// unstarted jobs, discards the WebKit page (purging DOM memory), and optionally removes
    /// on-disk PNGs strictly serialized behind any pending disk I/O.
    public func clearAllCaches(clearDisk: Bool = false) {
        cacheEpoch &+= 1
        memoryCache.removeAllObjects()
        failureCache.removeAllObjects()

        let queuedKeys = waitingQueue
        waitingQueue.removeAll()
        for key in queuedKeys {
            if let queuedJob = jobs.removeValue(forKey: key) {
                let waiters = queuedJob.waiters
                queuedJob.waiters = [:]
                for continuation in waiters.values {
                    continuation.resume(throwing: Failure.unavailable)
                }
            }
        }

        discardPage()
        if self === Self.shared {
            HCKaTeXRenderer.shared.clearAllCaches(clearDisk: clearDisk)
            HCInlineFormulaBaselineRegistry.reset()
        }
        if clearDisk, diskIOTail != nil || hasDiskCacheActivity || FileManager.default.fileExists(atPath: cacheDirectory.path) {
            hasDiskCacheActivity = false
            let dir = cacheDirectory
            enqueueDiskIO {
                try? FileManager.default.removeItem(at: dir)
            }
        }
    }

    /// Awaits all in-flight serialized disk writes/deletes (used by unit tests for deterministic assertions).
    public func waitForPendingDiskWrites() async {
        while let tail = diskIOTail {
            await tail.value
            if diskIOTail == tail { break }
        }
    }

    private func enqueueDiskIO(_ work: @escaping @Sendable () -> Void) {
        let previous = diskIOTail
        diskIOToken &+= 1
        let token = diskIOToken
        let next = Task { @MainActor [weak self] in
            await previous?.value
            await OffMainWork.run(priority: .utility) {
                work()
            }
            if let self, self.diskIOToken == token {
                self.diskIOTail = nil
            }
        }
        diskIOTail = next
    }

    /// Discards the underlying WebKit page if one exists.
    public func discardPage() {
        if let page = webPage {
            reset(page, because: .unavailable)
        }
    }

    // MARK: - Serial Queue & Waiter Lifecycle

    private func stopWaiting(_ waiterID: UUID, in targetJob: Job?, forKey key: String) {
        let resolvedJob = targetJob ?? jobs[key]
        guard let job = resolvedJob,
              let continuation = job.waiters.removeValue(forKey: waiterID) else {
            return
        }
        continuation.resume(throwing: CancellationError())
        if job.waiters.isEmpty, jobs[key] === job, let queueIndex = waitingQueue.firstIndex(of: key) {
            waitingQueue.remove(at: queueIndex)
            jobs[key] = nil
        }
    }

    private func drawNext() {
        guard !isDrawing, !waitingQueue.isEmpty else { return }
        let key = waitingQueue.removeFirst()
        guard let job = jobs[key] else {
            drawNext()
            return
        }
        if job.waiters.isEmpty {
            jobs[key] = nil
            drawNext()
            return
        }
        isDrawing = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let result: Result<HCMermaidRenderedDiagram, Failure>
            do {
                let diagram = try await self.drawWithCrashRecovery(job: job)
                result = .success(diagram)
            } catch let failure as Failure {
                result = .failure(failure)
            } catch {
                result = .failure(.unavailable)
            }
            self.finish(job: job, key: key, result: result)
            self.isDrawing = false
            self.drawNext()
        }
    }

    private func finish(job: Job, key: String, result: Result<HCMermaidRenderedDiagram, Failure>) {
        if jobs[key] === job {
            jobs[key] = nil
        }
        let epochMatches = (job.epoch == cacheEpoch)
        if epochMatches {
            switch result {
            case .success(let diagram):
                storeInMemory(diagram, forKey: key)
                hasDiskCacheActivity = true
                let dir = cacheDirectory
                let fileURL = dir.appendingPathComponent("\(key).png", isDirectory: false)
                let cgImage = diagram.cgImage
                enqueueDiskIO {
                    HCMermaidPNGCodec.writePNG(cgImage, to: fileURL, directory: dir)
                }
            case .failure(let failure) where !failure.isRetryable:
                failureCache.setObject(failure.message as NSString, forKey: key as NSString)
            case .failure:
                break
            }
        }

        let waiters = job.waiters
        job.waiters = [:]
        for continuation in waiters.values {
            continuation.resume(with: result)
        }
    }

    private func storeInMemory(_ diagram: HCMermaidRenderedDiagram, forKey key: String) {
        memoryCache.setObject(CacheEntry(diagram), forKey: key as NSString, cost: diagram.memoryCost)
    }

    // MARK: - WebKit Step Execution & Crash Recovery

    private func drawWithCrashRecovery(job: Job) async throws -> HCMermaidRenderedDiagram {
        guard job.epoch == cacheEpoch, !job.waiters.isEmpty else { throw Failure.unavailable }
        do {
            return try await drawOnce(job: job)
        } catch let failure as Failure where failure.kind == .processTerminated {
            guard job.epoch == cacheEpoch, !job.waiters.isEmpty else { throw Failure.unavailable }
            // WebContent crashed mid-render: the page was already discarded by `reset`; rebuild once transparently.
            return try await drawOnce(job: job)
        }
    }

    private func drawOnce(job: Job) async throws -> HCMermaidRenderedDiagram {
        let page: any HCMermaidRenderPage
        if let existing = webPage {
            page = existing
        } else {
            do {
                page = try makePage()
            } catch let failure as Failure {
                throw failure
            } catch {
                throw Failure.unavailable
            }
            webPage = page
            page.onTermination = { [weak self, weak page] in
                guard let self, let page else { return }
                self.reset(page, because: .processTerminated)
            }
        }

        do {
            if !isPageLoaded {
                try await step(on: page) { complete in
                    page.load(complete)
                }
                isPageLoaded = true
            }
            let rect = try await step(on: page) { complete in
                page.render(
                    source: job.source,
                    theme: job.theme,
                    maxWidth: job.maxWidth,
                    fontSize: job.fontSize,
                    completion: complete
                )
            }
            let diagram = try await step(on: page) { complete in
                page.snapshot(rect: rect, targetScale: job.scale, completion: complete)
            }
            return diagram
        } catch let failure as Failure {
            if failure.isRetryable {
                reset(page, because: failure)
            }
            throw failure
        }
    }

    /// Runs a single callback-based page step with strict single-resume guarantee and timeout protection.
    private func step<Value: Sendable>(
        on page: any HCMermaidRenderPage,
        start: (@escaping @MainActor (Result<Value, Failure>) -> Void) -> Void
    ) async throws -> Value {
        guard webPage === page else { throw Failure.unavailable }
        let value = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Value, Error>) in
            let stepID = UUID()
            let settlement = StepSettlement()
            let sleepFn = self.sleep
            let timeoutDuration = self.timeout

            let timeoutTask = Task { @MainActor [weak self, weak page] in
                do {
                    try await sleepFn(timeoutDuration)
                } catch {
                    return
                }
                guard !Task.isCancelled, let self, let page, self.pendingStep?.id == stepID else { return }
                self.reset(page, because: .timedOut)
            }

            let complete: @MainActor (Result<Value, Failure>) -> Void = { [weak self] result in
                guard !settlement.isSettled else { return }
                settlement.isSettled = true
                timeoutTask.cancel()
                if let self, self.pendingStep?.id == stepID {
                    self.pendingStep = nil
                }
                continuation.resume(with: result)
            }

            self.pendingStep = (stepID, { failure in
                complete(.failure(failure))
            })
            start(complete)
        }
        guard webPage === page else { throw Failure.unavailable }
        return value
    }

    private func reset(_ page: any HCMermaidRenderPage, because failure: Failure) {
        guard webPage === page else { return }
        webPage = nil
        isPageLoaded = false
        let pending = pendingStep
        pendingStep = nil
        pending?.fail(failure)
        page.discard()
    }
}
