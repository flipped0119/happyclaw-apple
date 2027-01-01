import Foundation
import HappyClawCore
import HappyClawSession

#if canImport(UIKit)
import UIKit
#endif

// MARK: - Offline KaTeX Rendering Engine

/// Single-instance offline KaTeX renderer backed by a zero-network `WKWebView` sandbox.
///
/// Key guarantees:
/// - Serial render queue: at most one formula renders at a time on a single reused `WKWebView`.
/// - Concurrent deduplication: simultaneous requests for the same `(latex, isDisplay, fontSize, isDark, scale)`
///   coalesce into one `Job`.
/// - Cancellation safety: cancelling one waiter never disturbs sibling waiters; unstarted queued jobs whose
///   waiters all cancel are evicted before touching WebKit. Every `CheckedContinuation` resumes at most once.
/// - Timeout & crash recovery: each WebKit step is bounded by `timeout`; `webViewWebContentProcessDidTerminate`
///   discards the dead page and transparently rebuilds & retries once.
/// - Bounded memory cache (`NSCache` with explicit `countLimit` and `totalCostLimit`) + off-main PNG disk cache
///   preserving baseline metadata; automatically evicts memory cache on `didReceiveMemoryWarningNotification`.
@MainActor
public final class HCKaTeXRenderer {
    #if DEBUG
    private static let defaultShared = HCKaTeXRenderer()
    private static var testSharedOverride: HCKaTeXRenderer?
    public static var shared: HCKaTeXRenderer { testSharedOverride ?? defaultShared }

    /// Temporarily redirects `HCKaTeXRenderer.shared` for a synchronous `@MainActor` call in tests
    /// so teardown integration tests stay isolated from the host cache directory and sibling tasks.
    public static func withSharedForTests<T>(
        _ renderer: HCKaTeXRenderer,
        operation: () throws -> T
    ) rethrows -> T {
        let previous = testSharedOverride
        testSharedOverride = renderer
        defer { testSharedOverride = previous }
        return try operation()
    }
    #else
    public static let shared = HCKaTeXRenderer()
    #endif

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
            Self(kind: .timedOut, message: "公式渲染超时", isRetryable: true)
        }

        public static var processTerminated: Self {
            Self(kind: .processTerminated, message: "公式渲染进程意外终止", isRetryable: true)
        }

        public static var unavailable: Self {
            Self(kind: .unavailable, message: "离线公式渲染引擎暂不可用", isRetryable: true)
        }
    }

    public nonisolated static let defaultDisplayMaxWidth: CGFloat = 2048
    public nonisolated static let defaultInlineMaxWidth: CGFloat = 1200
    public nonisolated static let defaultRenderScale: CGFloat = 2.0
    public nonisolated static let defaultMemoryCountLimit = 256
    public nonisolated static let defaultMemoryCostLimit = 24 * 1024 * 1024 // 24 MB
    public nonisolated static let maxSourceUTF8Bytes = 4_096

    private final class CacheEntry {
        let formula: HCKaTeXRenderedFormula
        init(_ formula: HCKaTeXRenderedFormula) { self.formula = formula }
    }

    private final class Job {
        let key: HCKaTeXRenderKey
        let maxWidth: CGFloat
        let epoch: UInt64
        var waiters: [UUID: CheckedContinuation<HCKaTeXRenderedFormula, Error>] = [:]

        init(key: HCKaTeXRenderKey, maxWidth: CGFloat, epoch: UInt64) {
            self.key = key
            self.maxWidth = maxWidth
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
    private let failureCache: NSCache<NSString, NSString>
    private let timeout: Duration
    private let cacheDirectory: URL
    private let makePage: () throws -> any HCKaTeXRenderPage
    private let sleep: @Sendable (Duration) async throws -> Void

    private var webPage: (any HCKaTeXRenderPage)?
    private var isPageLoaded = false
    private var pendingStep: (id: UUID, fail: @MainActor (Failure) -> Void)?
    private var jobs: [String: Job] = [:]
    private var waitingQueue: [String] = []
    private var isDrawing = false
    private var cacheEpoch: UInt64 = 0
    private var diskIOTail: Task<Void, Never>?
    private var diskIOToken: UInt64 = 0
    private var hasDiskCacheActivity = false
    nonisolated(unsafe) private var memoryWarningObserver: (any NSObjectProtocol)?

    /// Optional hook invoked whenever a new job enters `waitingQueue` (for deterministic tests).
    public var onJobQueued: (@MainActor (String) -> Void)?

    public init(
        timeout: Duration = .seconds(10),
        memoryCountLimit: Int = defaultMemoryCountLimit,
        memoryCostLimit: Int = defaultMemoryCostLimit,
        cacheDirectory: URL = URL.cachesDirectory.appendingPathComponent("katex-render", isDirectory: true),
        makePage: @escaping () throws -> any HCKaTeXRenderPage = { try WebKitKaTeXRenderPage() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        observeMemoryWarnings: Bool = true
    ) {
        self.timeout = timeout
        self.cacheDirectory = cacheDirectory
        self.makePage = makePage
        self.sleep = sleep

        let mem = NSCache<NSString, CacheEntry>()
        mem.countLimit = max(1, memoryCountLimit)
        mem.totalCostLimit = max(1, memoryCostLimit)
        self.memoryCache = mem

        let fail = NSCache<NSString, NSString>()
        fail.countLimit = 256
        fail.totalCostLimit = 128 * 1024
        self.failureCache = fail

        #if canImport(UIKit)
        if observeMemoryWarnings {
            memoryWarningObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.handleMemoryWarning()
                }
            }
        }
        #endif
    }

    deinit {
        if let observer = memoryWarningObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    public nonisolated static func cacheKey(
        latex: String,
        isDisplay: Bool,
        fontSize: CGFloat,
        isDark: Bool,
        scale: CGFloat = defaultRenderScale
    ) -> String {
        let normalized = HCLaTeXMathFormatter.stripDelimiters(latex)
        return HCKaTeXRenderKey(
            latex: normalized,
            isDisplay: isDisplay,
            fontSize: fontSize,
            isDark: isDark,
            scale: scale
        ).cacheKey
    }

    /// Current configured limits (exposed for deterministic unit tests).
    public var memoryCacheCountLimit: Int { memoryCache.countLimit }
    public var memoryCacheTotalCostLimit: Int { memoryCache.totalCostLimit }
    /// Monotonic cache epoch incremented on every `clearAllCaches` call to fence multi-formula batches.
    public var currentCacheEpoch: UInt64 { cacheEpoch }

    /// Renders a batch of formulas fenced to the `cacheEpoch` active at batch start.
    /// If account teardown (`clearAllCaches`) runs between formulas, remaining formulas are skipped
    /// immediately so stale-account TeX can never recreate the WebKit page or repopulate disk caches.
    /// Returns the number of items present in `memoryCache` when the batch finishes under the same epoch,
    /// or `nil` if the batch was fenced by teardown or cancelled.
    public func prewarmBatch(
        _ items: [(latex: String, fontSize: CGFloat)],
        isDisplay: Bool = false,
        isDark: Bool,
        scale: CGFloat = defaultRenderScale
    ) async -> Int? {
        let batchEpoch = cacheEpoch
        var cachedCount = 0
        for item in items {
            guard !Task.isCancelled, cacheEpoch == batchEpoch else { return nil }
            if cachedFormula(
                latex: item.latex,
                isDisplay: isDisplay,
                fontSize: item.fontSize,
                isDark: isDark,
                scale: scale
            ) != nil {
                cachedCount += 1
                continue
            }
            if cachedFailure(
                latex: item.latex,
                isDisplay: isDisplay,
                fontSize: item.fontSize,
                isDark: isDark,
                scale: scale
            ) != nil {
                continue
            }
            if (try? await render(
                latex: item.latex,
                isDisplay: isDisplay,
                fontSize: item.fontSize,
                isDark: isDark,
                scale: scale,
                cancellable: true
            )) != nil {
                guard !Task.isCancelled, cacheEpoch == batchEpoch else { return nil }
                cachedCount += 1
            } else {
                guard !Task.isCancelled, cacheEpoch == batchEpoch else { return nil }
            }
        }
        guard !Task.isCancelled, cacheEpoch == batchEpoch else { return nil }
        return cachedCount
    }

    /// Synchronous memory-cache lookup for first-frame rendering without placeholder flash.
    public func cachedFormula(
        latex: String,
        isDisplay: Bool,
        fontSize: CGFloat,
        isDark: Bool,
        scale: CGFloat = defaultRenderScale
    ) -> HCKaTeXRenderedFormula? {
        let key = Self.cacheKey(latex: latex, isDisplay: isDisplay, fontSize: fontSize, isDark: isDark, scale: scale)
        return memoryCache.object(forKey: key as NSString)?.formula
    }

    /// Synchronous non-retryable failure-cache lookup so broken LaTeX stays on its fallback without re-invoking WebKit.
    public func cachedFailure(
        latex: String,
        isDisplay: Bool,
        fontSize: CGFloat,
        isDark: Bool,
        scale: CGFloat = defaultRenderScale
    ) -> Failure? {
        let key = Self.cacheKey(latex: latex, isDisplay: isDisplay, fontSize: fontSize, isDark: isDark, scale: scale)
        guard let message = failureCache.object(forKey: key as NSString) else { return nil }
        return .sourceError(message as String)
    }

    /// Streaming-safe entry point: skips WebKit rendering while `isStreaming == true`.
    public func renderIfReady(
        latex: String,
        isStreaming: Bool,
        isDisplay: Bool,
        fontSize: CGFloat,
        isDark: Bool,
        scale: CGFloat = defaultRenderScale,
        cancellable: Bool = true
    ) async throws -> HCKaTeXRenderedFormula? {
        guard !isStreaming else { return nil }
        return try await render(
            latex: latex,
            isDisplay: isDisplay,
            fontSize: fontSize,
            isDark: isDark,
            scale: scale,
            cancellable: cancellable
        )
    }

    /// Renders a LaTeX formula into a crisp bitmap with baseline metadata, checking memory and off-main disk caches first.
    public func render(
        latex: String,
        isDisplay: Bool,
        fontSize: CGFloat,
        isDark: Bool,
        scale: CGFloat = defaultRenderScale,
        cancellable: Bool = true
    ) async throws -> HCKaTeXRenderedFormula {
        if cancellable { try Task.checkCancellation() }
        let normalized = HCLaTeXMathFormatter.stripDelimiters(latex)
        guard !normalized.isEmpty else {
            throw Failure.sourceError("LaTeX 公式为空")
        }
        guard normalized.utf8.count <= Self.maxSourceUTF8Bytes else {
            throw Failure.sourceError("LaTeX 公式超过渲染上限，已回退文本排版")
        }

        let renderKey = HCKaTeXRenderKey(
            latex: normalized,
            isDisplay: isDisplay,
            fontSize: fontSize,
            isDark: isDark,
            scale: scale
        )
        let key = renderKey.cacheKey
        if let hit = memoryCache.object(forKey: key as NSString) {
            return hit.formula
        }
        if let cachedError = failureCache.object(forKey: key as NSString) {
            throw Failure.sourceError(cachedError as String)
        }

        let readEpoch = cacheEpoch
        let fileURL = cacheDirectory.appendingPathComponent("\(key).png", isDirectory: false)
        await diskIOTail?.value
        if cancellable { try Task.checkCancellation() }
        guard readEpoch == cacheEpoch else { throw Failure.unavailable }

        let diskFormula = await OffMainWork.run(priority: .userInitiated) {
            HCKaTeXPNGCodec.decodePNG(at: fileURL, scale: scale)
        }
        if cancellable { try Task.checkCancellation() }
        guard readEpoch == cacheEpoch else { throw Failure.unavailable }
        if let diskFormula {
            storeInMemory(diskFormula, forKey: key)
            return diskFormula
        }

        let maxWidth = isDisplay ? Self.defaultDisplayMaxWidth : Self.defaultInlineMaxWidth
        let waiterID = UUID()
        let jobRef = WeakJobRef()
        let formula = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<HCKaTeXRenderedFormula, Error>) in
                if cancellable && Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let hit = memoryCache.object(forKey: key as NSString) {
                    continuation.resume(returning: hit.formula)
                    return
                }
                if let cachedError = failureCache.object(forKey: key as NSString) {
                    continuation.resume(throwing: Failure.sourceError(cachedError as String))
                    return
                }

                let job: Job
                var newlyQueued = false
                if let existing = jobs[key], existing.epoch == cacheEpoch {
                    job = existing
                } else {
                    job = Job(key: renderKey, maxWidth: maxWidth, epoch: cacheEpoch)
                    jobs[key] = job
                    waitingQueue.append(key)
                    newlyQueued = true
                }
                jobRef.job = job
                job.waiters[waiterID] = continuation
                if newlyQueued {
                    onJobQueued?(normalized)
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
        return formula
    }

    /// Evicts in-memory bitmaps and releases idle WebKit page memory on iOS memory pressure.
    public func handleMemoryWarning() {
        memoryCache.removeAllObjects()
        failureCache.removeAllObjects()
        if !isDrawing {
            discardPage()
        }
    }

    /// Clears memory & failure caches, fences in-flight jobs via `cacheEpoch`, drains queued unstarted
    /// jobs, discards the WebKit page, and optionally wipes on-disk PNGs serialized behind pending I/O.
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

    public func discardPage() {
        if let page = webPage {
            reset(page, because: .unavailable)
        }
    }

    // MARK: - Serial Queue & Waiter Lifecycle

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
            let result: Result<HCKaTeXRenderedFormula, Failure>
            do {
                let formula = try await self.drawWithCrashRecovery(job: job)
                result = .success(formula)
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

    private func finish(job: Job, key: String, result: Result<HCKaTeXRenderedFormula, Failure>) {
        if jobs[key] === job {
            jobs[key] = nil
        }
        let epochMatches = (job.epoch == cacheEpoch)
        if epochMatches {
            switch result {
            case .success(let formula):
                storeInMemory(formula, forKey: key)
                hasDiskCacheActivity = true
                let dir = cacheDirectory
                let fileURL = dir.appendingPathComponent("\(key).png", isDirectory: false)
                enqueueDiskIO {
                    HCKaTeXPNGCodec.writePNG(formula, to: fileURL, directory: dir)
                }
            case .failure(let failure) where !failure.isRetryable:
                failureCache.setObject(failure.message as NSString, forKey: key as NSString, cost: max(1, failure.message.utf8.count))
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

    private func storeInMemory(_ formula: HCKaTeXRenderedFormula, forKey key: String) {
        memoryCache.setObject(CacheEntry(formula), forKey: key as NSString, cost: formula.memoryCost)
    }

    // MARK: - WebKit Step Execution & Crash Recovery

    private func drawWithCrashRecovery(job: Job) async throws -> HCKaTeXRenderedFormula {
        guard job.epoch == cacheEpoch, !job.waiters.isEmpty else { throw Failure.unavailable }
        do {
            return try await drawOnce(job: job)
        } catch let failure as Failure where failure.kind == .processTerminated {
            guard job.epoch == cacheEpoch, !job.waiters.isEmpty else { throw Failure.unavailable }
            return try await drawOnce(job: job)
        }
    }

    private func drawOnce(job: Job) async throws -> HCKaTeXRenderedFormula {
        let page: any HCKaTeXRenderPage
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
            let metrics = try await step(on: page) { complete in
                page.render(
                    latex: job.key.latex,
                    isDisplay: job.key.isDisplay,
                    fontSize: job.key.fontSize,
                    isDark: job.key.isDark,
                    maxWidth: job.maxWidth,
                    completion: complete
                )
            }
            let preservesColors = HCKaTeXRenderedFormula.usesExplicitColor(job.key.latex)
            let formula = try await step(on: page) { complete in
                page.snapshot(
                    metrics: metrics,
                    isDisplay: job.key.isDisplay,
                    targetScale: job.key.scale,
                    preservesOriginalColors: preservesColors,
                    completion: complete
                )
            }
            return formula
        } catch let failure as Failure {
            if failure.isRetryable {
                reset(page, because: failure)
            }
            throw failure
        }
    }

    private func step<Value: Sendable>(
        on page: any HCKaTeXRenderPage,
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

    private func reset(_ page: any HCKaTeXRenderPage, because failure: Failure) {
        guard webPage === page else { return }
        webPage = nil
        isPageLoaded = false
        let pending = pendingStep
        pendingStep = nil
        pending?.fail(failure)
        page.discard()
    }
}
