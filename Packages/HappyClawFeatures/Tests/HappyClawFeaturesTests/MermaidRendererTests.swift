import CoreGraphics
import Foundation
import SwiftUI
import Testing
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
@testable import HappyClawFeatures

@Suite("Mermaid offline renderer, cache, cancellation, recovery & display policy")
@MainActor
struct MermaidRendererTests {

    // MARK: - Test Helpers

    private static func makeTempCacheDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-mermaid-tests-\(UUID().uuidString)", isDirectory: true)
    }

    private static func makeTestDiagram(width: Int = 240, height: Int = 120, scale: CGFloat = 2.0) -> HCMermaidRenderedDiagram {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        )!
        ctx.setFillColor(red: 0.78, green: 0.39, blue: 0.26, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let cg = ctx.makeImage()!
        return HCMermaidRenderedDiagram(
            cgImage: cg,
            logicalSize: CGSize(width: CGFloat(width) / scale, height: CGFloat(height) / scale),
            scale: scale
        )
    }

    /// Deterministic fake clock driven explicitly by tests (zero wall-clock sleeps).
    private final class ManualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
        private var armedCount = 0
        private var sleepWaiters: [CheckedContinuation<Void, Never>] = []

        func sleep(_ duration: Duration) async throws {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    lock.lock()
                    if Task.isCancelled {
                        lock.unlock()
                        cont.resume(throwing: CancellationError())
                        return
                    }
                    waiters[id] = cont
                    armedCount += 1
                    let ready = sleepWaiters
                    sleepWaiters.removeAll()
                    lock.unlock()
                    for r in ready { r.resume() }
                }
            } onCancel: {
                self.lock.lock()
                let cont = self.waiters.removeValue(forKey: id)
                self.lock.unlock()
                cont?.resume(throwing: CancellationError())
            }
        }

        func waitUntilArmed() async {
            let alreadyArmed: Bool = {
                lock.lock()
                defer { lock.unlock() }
                return !waiters.isEmpty
            }()
            if alreadyArmed { return }
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                lock.lock()
                if !waiters.isEmpty {
                    lock.unlock()
                    cont.resume()
                    return
                }
                sleepWaiters.append(cont)
                lock.unlock()
            }
        }

        func fireAll() {
            lock.lock()
            let current = waiters
            waiters.removeAll()
            lock.unlock()
            for cont in current.values {
                cont.resume()
            }
        }
    }

    /// Controllable mock page with explicit step gates for concurrency/cancellation/crash testing.
    @MainActor
    private final class MockMermaidRenderPage: HCMermaidRenderPage {
        struct RenderCall {
            let source: String
            let theme: HCMermaidTheme
            let maxWidth: CGFloat
            let fontSize: CGFloat
            let complete: @MainActor (Result<CGRect, HCMermaidRenderer.Failure>) -> Void
        }

        var onTermination: (@MainActor () -> Void)?
        var loadCalls = 0
        var renderCalls: [String] = []
        var snapshotCalls = 0
        var discardCalls = 0

        var onLoad: ((@escaping @MainActor (Result<Void, HCMermaidRenderer.Failure>) -> Void) -> Void)?
        var onRender: ((RenderCall) -> Void)?
        var onSnapshot: ((CGRect, @escaping @MainActor (Result<HCMermaidRenderedDiagram, HCMermaidRenderer.Failure>) -> Void) -> Void)?

        func load(_ complete: @escaping @MainActor (Result<Void, HCMermaidRenderer.Failure>) -> Void) {
            loadCalls += 1
            if let onLoad {
                onLoad(complete)
            } else {
                complete(.success(()))
            }
        }

        func render(
            source: String,
            theme: HCMermaidTheme,
            maxWidth: CGFloat,
            fontSize: CGFloat,
            completion: @escaping @MainActor (Result<CGRect, HCMermaidRenderer.Failure>) -> Void
        ) {
            renderCalls.append(source)
            if let onRender {
                onRender(RenderCall(source: source, theme: theme, maxWidth: maxWidth, fontSize: fontSize, complete: completion))
            } else {
                completion(.success(CGRect(x: 48, y: 48, width: 240, height: 120)))
            }
        }

        func snapshot(
            rect: CGRect,
            targetScale: CGFloat,
            completion: @escaping @MainActor (Result<HCMermaidRenderedDiagram, HCMermaidRenderer.Failure>) -> Void
        ) {
            snapshotCalls += 1
            if let onSnapshot {
                onSnapshot(rect, completion)
            } else {
                completion(.success(MermaidRendererTests.makeTestDiagram(scale: targetScale)))
            }
        }

        func discard() {
            discardCalls += 1
        }
    }

    // MARK: - Bundle Resources & CSP

    @Test("Bundled offline Mermaid resources exist in Bundle.module with strict zero-network CSP")
    func bundledResourcesExistWithStrictCSP() throws {
        let htmlURL = try #require(HCMermaidResources.renderHTMLURL())
        let scriptURL = try #require(HCMermaidResources.mermaidScriptURL())
        let licenseURL = try #require(HCMermaidResources.licenseURL())

        #expect(FileManager.default.fileExists(atPath: htmlURL.path))
        #expect(FileManager.default.fileExists(atPath: scriptURL.path))
        #expect(FileManager.default.fileExists(atPath: licenseURL.path))
        #expect(htmlURL.deletingLastPathComponent() == scriptURL.deletingLastPathComponent())

        let html = try String(contentsOf: htmlURL, encoding: .utf8)
        #expect(html.contains("default-src 'none'"))
        #expect(html.contains("script-src 'self'"))
        #expect(html.contains("mermaid-render.js"))

        let license = try String(contentsOf: licenseURL, encoding: .utf8)
        #expect(license.contains("MIT License"))
    }

    // MARK: - Memory & Disk Caching + Theme Isolation

    @Test("Memory and off-main disk caches prevent redundant WebKit renders and isolate light/dark themes")
    func memoryAndDiskCacheAndThemeIsolation() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var pagesCreated = 0
        let page = MockMermaidRenderPage()
        let renderer1 = HCMermaidRenderer(cacheDirectory: dir, makePage: {
            pagesCreated += 1
            return page
        })

        let light = HCMermaidTheme.default(isDark: false)
        let dark = HCMermaidTheme.default(isDark: true)
        let source = "flowchart LR\n  A --> B"

        // First render hits page and populates memory + disk caches.
        let first = try await renderer1.render(source: source, theme: light)
        #expect(pagesCreated == 1)
        #expect(page.loadCalls == 1)
        #expect(page.renderCalls == [source])
        #expect(first.cgImage.width == 240)
        #expect(renderer1.cachedDiagram(source: source, theme: light) != nil)
        #expect(renderer1.cachedDiagram(source: source, theme: dark) == nil)

        // Second render with identical inputs hits memory cache without touching WebKit.
        let second = try await renderer1.render(source: source, theme: light)
        #expect(page.renderCalls.count == 1)
        #expect(second.cgImage === first.cgImage)

        // Dark theme uses a distinct cache key and renders independently.
        _ = try await renderer1.render(source: source, theme: dark)
        #expect(page.renderCalls.count == 2)
        #expect(HCMermaidRenderer.cacheKey(source: source, theme: light) != HCMermaidRenderer.cacheKey(source: source, theme: dark))

        await renderer1.waitForPendingDiskWrites()

        // A brand-new renderer instance pointing to the same cache directory loads from disk without creating a WebKit page.
        var secondPagesCreated = 0
        let renderer2 = HCMermaidRenderer(cacheDirectory: dir, makePage: {
            secondPagesCreated += 1
            return MockMermaidRenderPage()
        })
        let fromDisk = try await renderer2.render(source: source, theme: light)
        #expect(secondPagesCreated == 0)
        #expect(fromDisk.cgImage.width == 240)
        #expect(fromDisk.cgImage.height == 120)
        #expect(renderer2.cachedDiagram(source: source, theme: light) != nil)
    }

    // MARK: - Concurrent Deduplication & Per-Waiter Cancellation

    @Test("Concurrent requests with the same key coalesce into one Job and cancelling one waiter keeps sibling alive")
    func concurrentDedupAndSingleWaiterCancellation() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var renderStartedCont: CheckedContinuation<Void, Never>?
        var finishRender: (@MainActor (Result<CGRect, HCMermaidRenderer.Failure>) -> Void)?
        let page = MockMermaidRenderPage()
        page.onRender = { call in
            finishRender = call.complete
            renderStartedCont?.resume()
            renderStartedCont = nil
        }

        let renderer = HCMermaidRenderer(cacheDirectory: dir, makePage: { page })
        let theme = HCMermaidTheme.default(isDark: false)
        let source = "sequenceDiagram\n  A->>B: Ping"

        let renderStarted = Task<Void, Never> { @MainActor in
            await withCheckedContinuation { cont in
                if finishRender != nil {
                    cont.resume()
                } else {
                    renderStartedCont = cont
                }
            }
        }

        let waiter1 = Task { try await renderer.render(source: source, theme: theme, cancellable: true) }
        let waiter2 = Task { try await renderer.render(source: source, theme: theme, cancellable: true) }

        await renderStarted.value
        #expect(page.renderCalls.count == 1)

        // Cancel waiter1 while the single coalesced render is in flight.
        waiter1.cancel()
        do {
            _ = try await waiter1.value
            Issue.record("waiter1 should have been cancelled")
        } catch is CancellationError {
            // Expected.
        }

        // Complete the render; waiter2 must still receive the rendered diagram cleanly.
        finishRender?(.success(CGRect(x: 0, y: 0, width: 240, height: 120)))
        let diagram = try await waiter2.value
        #expect(diagram.cgImage.width == 240)
        #expect(page.renderCalls.count == 1)
    }

    @Test("Queued unstarted job is skipped when all its waiters cancel")
    func queuedJobSkippedWhenAllWaitersCancel() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var firstStartedCont: CheckedContinuation<Void, Never>?
        var finishFirstRender: (@MainActor (Result<CGRect, HCMermaidRenderer.Failure>) -> Void)?
        let page = MockMermaidRenderPage()
        page.onRender = { call in
            if call.source == "flowchart LR\n  A --> B" {
                finishFirstRender = call.complete
                firstStartedCont?.resume()
                firstStartedCont = nil
            } else {
                call.complete(.success(CGRect(x: 0, y: 0, width: 240, height: 120)))
            }
        }

        let neverTimeout = ManualClock()
        let renderer = HCMermaidRenderer(cacheDirectory: dir, makePage: { page }, sleep: { try await neverTimeout.sleep($0) })
        let theme = HCMermaidTheme.default(isDark: false)
        let firstSrc = "flowchart LR\n  A --> B"
        let queuedSrc = "flowchart LR\n  C --> D"
        let thirdSrc = "flowchart LR\n  E --> F"

        let firstStarted = Task<Void, Never> { @MainActor in
            await withCheckedContinuation { cont in
                if finishFirstRender != nil { cont.resume() } else { firstStartedCont = cont }
            }
        }

        let task1 = Task { try await renderer.render(source: firstSrc, theme: theme, cancellable: true) }
        await firstStarted.value

        // Deterministically wait until both queuedSrc and thirdSrc are registered in waitingQueue.
        var queuedSources: Set<String> = []
        var bothQueuedCont: CheckedContinuation<Void, Never>?
        renderer.onJobQueued = { src in
            queuedSources.insert(src)
            if queuedSources.contains(queuedSrc) && queuedSources.contains(thirdSrc) {
                bothQueuedCont?.resume()
                bothQueuedCont = nil
            }
        }
        let bothQueued = Task<Void, Never> { @MainActor in
            await withCheckedContinuation { cont in
                if queuedSources.contains(queuedSrc) && queuedSources.contains(thirdSrc) {
                    cont.resume()
                } else {
                    bothQueuedCont = cont
                }
            }
        }

        // Enqueue second and third jobs while first is busy.
        let task2 = Task { try await renderer.render(source: queuedSrc, theme: theme, cancellable: true) }
        let task3 = Task { try await renderer.render(source: thirdSrc, theme: theme, cancellable: true) }
        await bothQueued.value

        // Cancel task2 before first completes; queuedSrc must never be rendered.
        task2.cancel()
        do {
            _ = try await task2.value
            Issue.record("task2 should have been cancelled")
        } catch is CancellationError {
            // Expected.
        }

        finishFirstRender?(.success(CGRect(x: 0, y: 0, width: 240, height: 120)))
        _ = try await task1.value
        _ = try await task3.value

        #expect(page.renderCalls == [firstSrc, thirdSrc])
    }

    // MARK: - Timeout, Source Error Caching & Retry

    @Test("Step timeout resets hung WebKit page and subsequent retry succeeds on a fresh page")
    func timeoutResetsPageAndAllowsRetry() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let clock = ManualClock()
        var pages: [MockMermaidRenderPage] = []
        let renderer = HCMermaidRenderer(
            timeout: .seconds(12),
            cacheDirectory: dir,
            makePage: {
                let p = MockMermaidRenderPage()
                if pages.isEmpty {
                    // First page hangs during render (never invokes completion).
                    p.onRender = { _ in }
                }
                pages.append(p)
                return p
            },
            sleep: { duration in try await clock.sleep(duration) }
        )

        let theme = HCMermaidTheme.default(isDark: false)
        let source = "flowchart TD\n  Start --> End"

        let timedOutTask = Task { try await renderer.render(source: source, theme: theme) }
        await clock.waitUntilArmed()
        clock.fireAll()

        do {
            _ = try await timedOutTask.value
            Issue.record("Expected timedOut failure")
        } catch let failure as HCMermaidRenderer.Failure {
            #expect(failure == .timedOut)
            #expect(failure.isRetryable)
        }
        #expect(pages.count == 1)
        #expect(pages[0].discardCalls == 1)

        // Retry creates a fresh page and succeeds (retryable timeout was not cached as permanent failure).
        let recovered = try await renderer.render(source: source, theme: theme)
        #expect(pages.count == 2)
        #expect(recovered.cgImage.width == 240)
    }

    @Test("Non-retryable source error is cached until forceRetry clears it")
    func sourceErrorCachingAndForceRetry() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var shouldFail = true
        let page = MockMermaidRenderPage()
        page.onRender = { call in
            if shouldFail {
                call.complete(.failure(.sourceError("Parse error on line 2")))
            } else {
                call.complete(.success(CGRect(x: 0, y: 0, width: 240, height: 120)))
            }
        }
        let renderer = HCMermaidRenderer(cacheDirectory: dir, makePage: { page })
        let theme = HCMermaidTheme.default(isDark: false)
        let source = "flowchart LR\n  A -->>"

        do {
            _ = try await renderer.render(source: source, theme: theme)
            Issue.record("Expected source error")
        } catch let failure as HCMermaidRenderer.Failure {
            #expect(failure.kind == .sourceError)
            #expect(!failure.isRetryable)
            #expect(failure.message == "Parse error on line 2")
        }
        #expect(page.renderCalls.count == 1)
        #expect(page.discardCalls == 0)

        // Second normal call hits failureCache without invoking WebKit again, and cachedFailure hits synchronously.
        #expect(renderer.cachedFailure(source: source, theme: theme)?.kind == .sourceError)
        do {
            _ = try await renderer.render(source: source, theme: theme)
            Issue.record("Expected cached source error")
        } catch let failure as HCMermaidRenderer.Failure {
            #expect(failure.kind == .sourceError)
        }
        #expect(page.renderCalls.count == 1)

        // Explicit forceRetry clears the cached failure and re-runs render.
        shouldFail = false
        let retried = try await renderer.render(source: source, theme: theme, forceRetry: true)
        #expect(page.renderCalls.count == 2)
        #expect(retried.cgImage.width == 240)
        #expect(renderer.cachedFailure(source: source, theme: theme) == nil)
    }

    // MARK: - WebContent Process Termination Recovery

    @Test("WebContent termination mid-render automatically rebuilds the page and succeeds on single retry")
    func webContentCrashAutoRecoversOnce() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var pages: [MockMermaidRenderPage] = []
        let renderer = HCMermaidRenderer(cacheDirectory: dir, makePage: {
            let page = MockMermaidRenderPage()
            let index = pages.count
            if index == 0 {
                // Simulate WKWebView WebContent process crash mid-render.
                page.onRender = { _ in
                    page.onTermination?()
                }
            }
            pages.append(page)
            return page
        })

        let theme = HCMermaidTheme.default(isDark: false)
        let result = try await renderer.render(source: "flowchart LR\n  Crash --> Recover", theme: theme)
        #expect(result.cgImage.width == 240)
        #expect(pages.count == 2)
        #expect(pages[0].discardCalls == 1)
        #expect(pages[1].loadCalls == 1)
        #expect(pages[1].renderCalls.count == 1)
    }

    @Test("Repeated WebContent crashes stop after one automatic retry and surface retryable failure")
    func repeatedWebContentCrashDoesNotLoopInfinitely() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var pages: [MockMermaidRenderPage] = []
        let renderer = HCMermaidRenderer(cacheDirectory: dir, makePage: {
            let page = MockMermaidRenderPage()
            page.onRender = { _ in
                page.onTermination?()
            }
            pages.append(page)
            return page
        })

        do {
            _ = try await renderer.render(source: "flowchart LR\n  A --> B", theme: .default(isDark: false))
            Issue.record("Expected processTerminated failure")
        } catch let failure as HCMermaidRenderer.Failure {
            #expect(failure == .processTerminated)
            #expect(failure.isRetryable)
        }
        #expect(pages.count == 2)
        #expect(pages[0].discardCalls == 1)
        #expect(pages[1].discardCalls == 1)
    }

    @Test("Idle WebContent termination between renders transparently recreates the page on next request")
    func idleWebContentTerminationRebuildsOnNextRequest() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var pages: [MockMermaidRenderPage] = []
        let renderer = HCMermaidRenderer(cacheDirectory: dir, makePage: {
            let page = MockMermaidRenderPage()
            pages.append(page)
            return page
        })
        let theme = HCMermaidTheme.default(isDark: false)

        _ = try await renderer.render(source: "flowchart LR\n  A --> B", theme: theme)
        #expect(pages.count == 1)

        // Crash while idle between renders.
        pages[0].onTermination?()
        #expect(pages[0].discardCalls == 1)

        let second = try await renderer.render(source: "flowchart LR\n  B --> C", theme: theme)
        #expect(second.cgImage.width == 240)
        #expect(pages.count == 2)
        #expect(pages[1].loadCalls == 1)
    }

    // MARK: - Streaming Protection, Bounds Parsing, Theme Config, Policy & Zoom Geometry

    @Test("Streaming guard skips WebKit rendering and writes nothing to caches until streaming finishes")
    func streamingGuardSkipsRenderingAndCaching() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var pagesCreated = 0
        let renderer = HCMermaidRenderer(cacheDirectory: dir, makePage: {
            pagesCreated += 1
            return MockMermaidRenderPage()
        })
        let theme = HCMermaidTheme.default(isDark: false)
        let source = "flowchart LR\n  A --> B"

        let streamingResult = try await renderer.renderIfReady(source: source, isStreaming: true, theme: theme)
        #expect(streamingResult == nil)
        #expect(pagesCreated == 0)
        #expect(renderer.cachedDiagram(source: source, theme: theme) == nil)
        #expect(!FileManager.default.fileExists(atPath: dir.path))

        let settledResult = try await renderer.renderIfReady(source: source, isStreaming: false, theme: theme)
        #expect(settledResult != nil)
        #expect(pagesCreated == 1)

        // Empty and oversized sources fail immediately as non-retryable sourceError without touching WebKit.
        var rejectedPages = 0
        let guardRenderer = HCMermaidRenderer(cacheDirectory: dir, makePage: {
            rejectedPages += 1
            return MockMermaidRenderPage()
        })
        for invalid in ["   \n\t ", String(repeating: "A-->B\n", count: 12_000)] {
            do {
                _ = try await guardRenderer.render(source: invalid, theme: theme)
                Issue.record("Expected sourceError for empty/oversized input")
            } catch let failure as HCMermaidRenderer.Failure {
                #expect(failure.kind == .sourceError)
                #expect(!failure.isRetryable)
            }
        }
        #expect(rejectedPages == 0)
    }

    @Test("WebKit bounds parser distinguishes sourceError, clamps oversized boxes, and rejects invalid shapes")
    func boundsParserCases() {
        let valid = WebKitMermaidRenderPage.bounds(from: [NSNumber(value: 48), NSNumber(value: 48), NSNumber(value: 420), NSNumber(value: 180)])
        if case let .success(rect) = valid {
            #expect(rect == CGRect(x: 48, y: 48, width: 420, height: 180))
        } else {
            Issue.record("Expected valid rect")
        }

        // Clamps negative origins to 0, extreme positive origins to capOrigin, and oversized boxes to safe memory bounds.
        let oversized = WebKitMermaidRenderPage.bounds(
            from: [NSNumber(value: -20), NSNumber(value: -10), NSNumber(value: 99_999), NSNumber(value: 99_999)],
            maxWidth: 1024
        )
        if case let .success(rect) = oversized {
            let expectedW: CGFloat = 1024 + 128
            let expectedH: CGFloat = min(expectedW * 2, 3200 * WebKitMermaidRenderPage.density)
            #expect(rect.origin == .zero)
            #expect(rect.width == expectedW)
            #expect(rect.height == expectedH)
        } else {
            Issue.record("Expected clamped oversized rect")
        }

        let extremeOrigin = WebKitMermaidRenderPage.bounds(
            from: [NSNumber(value: 500_000), NSNumber(value: 500_000), NSNumber(value: 200), NSNumber(value: 100)],
            maxWidth: 1024
        )
        if case let .success(rect) = extremeOrigin {
            let expectedOriginCap: CGFloat = 1024 + 128
            #expect(rect.origin.x == expectedOriginCap)
            #expect(rect.origin.y == expectedOriginCap)
        } else {
            Issue.record("Expected clamped extreme-origin rect")
        }

        // cacheKey sanitizes non-finite/extreme CGFloat values without trapping.
        let light = HCMermaidTheme.default(isDark: false)
        let kInf = HCMermaidRenderer.cacheKey(source: "A-->B", theme: light, maxWidth: .infinity, fontSize: .nan, scale: .infinity)
        let kDefault = HCMermaidRenderer.cacheKey(source: "A-->B", theme: light)
        #expect(kInf == kDefault)
        #expect(!HCMermaidRenderer.cacheKey(source: "A-->B", theme: light, maxWidth: -50, fontSize: 0, scale: -2).isEmpty)

        let syntaxErr = WebKitMermaidRenderPage.bounds(from: ["sourceError": "Syntax error in text"])
        if case let .failure(err) = syntaxErr {
            #expect(err.kind == .sourceError)
            #expect(!err.isRetryable)
            #expect(err.message == "Syntax error in text")
        } else {
            Issue.record("Expected sourceError")
        }

        let invalidInputs: [Any?] = [
            [NSNumber(value: 0), NSNumber(value: 0), NSNumber(value: 0), NSNumber(value: 100)],
            [NSNumber(value: 0), NSNumber(value: 0), NSNumber(value: Double.nan), NSNumber(value: 100)],
            [NSNumber(value: 0), NSNumber(value: 0), NSNumber(value: Double.infinity), NSNumber(value: 100)],
            [NSNumber(value: 10), NSNumber(value: 10), NSNumber(value: 100)],
            "unexpected-string",
            nil,
        ]
        for bad in invalidInputs {
            if case let .failure(err) = WebKitMermaidRenderPage.bounds(from: bad) {
                #expect(err == .unavailable)
            } else {
                Issue.record("Invalid bounds input should fail as unavailable")
            }
        }
    }

    @Test("Theme config aligns with HappyClaw palettes and display policy degrades gracefully to structure or source")
    func themeAndDisplayPolicy() {
        let lightTokens = HappyClawColorTokens.resolve(palette: .orange, isDark: false)
        let darkTokens = HappyClawColorTokens.resolve(palette: .orange, isDark: true)
        let tealTokens = HappyClawColorTokens.resolve(palette: .teal, isDark: false)

        let lightTheme = HCMermaidTheme.from(tokens: lightTokens)
        let darkTheme = HCMermaidTheme.from(tokens: darkTokens)
        let tealTheme = HCMermaidTheme.from(tokens: tealTokens)

        #expect(!lightTheme.isDark && darkTheme.isDark)
        #expect(lightTheme.cacheSignature != darkTheme.cacheSignature)
        #expect(lightTheme.cacheSignature != tealTheme.cacheSignature)

        let jsConfig = darkTheme.jsConfig(fontSize: 14)
        #expect((jsConfig["isDark"] as? Bool) == true)
        #expect((jsConfig["background"] as? String) == darkTokens.codeBackground.hex)
        let vars = jsConfig["themeVariables"] as? [String: Any]
        #expect((vars?["primaryTextColor"] as? String) == darkTokens.textPrimary.hex)
        #expect((vars?["primaryBorderColor"] as? String) == darkTokens.accent.hex)

        // Display mode & graceful fallback policy + card titles
        #expect(HCMermaidDisplayPolicy.availableModes(hasStructure: true) == [.diagram, .structure, .source])
        #expect(HCMermaidDisplayPolicy.availableModes(hasStructure: false) == [.diagram, .source])
        #expect(HCMermaidDisplayPolicy.resolveInline(selected: .diagram, isStreaming: true, hasStructure: true) == .streamingSource)
        #expect(HCMermaidDisplayPolicy.resolveInline(selected: .structure, isStreaming: false, hasStructure: false) == .diagram)
        #expect(HCMermaidDisplayPolicy.failureFallback(hasStructure: true) == .structure)
        #expect(HCMermaidDisplayPolicy.failureFallback(hasStructure: false) == .source)
        #expect(HCMermaidDisplayPolicy.cardTitle(from: "流程结构预览 · Flowchart") == "流程图 · Flowchart")
        #expect(HCMermaidDisplayPolicy.cardTitle(from: "时序结构预览 · Sequence") == "时序图 · Sequence")
        #expect(HCMermaidDisplayPolicy.cardTitle(from: "甘特图源码 · Gantt") == "甘特图 · Gantt")
        #expect(HCMermaidDisplayPolicy.cardTitle(from: "Mermaid 结构预览") == "Mermaid 图表")

        // HCMermaidFullscreenRequest compares diagram cgImage identity, not just logicalSize.
        let parsed = HCMermaidParseMemo.Parsed(title: "流程图 · Flowchart", edges: [])
        let diag1 = Self.makeTestDiagram(width: 240, height: 120)
        let diag2 = Self.makeTestDiagram(width: 240, height: 120)
        let req1 = HCMermaidFullscreenRequest(source: "A-->B", parsed: parsed, initialMode: .diagram, initialDiagram: diag1, initialThemeSignature: lightTheme.cacheSignature)
        let req1Copy = HCMermaidFullscreenRequest(source: "A-->B", parsed: parsed, initialMode: .diagram, initialDiagram: diag1, initialThemeSignature: lightTheme.cacheSignature)
        let req2 = HCMermaidFullscreenRequest(source: "A-->B", parsed: parsed, initialMode: .diagram, initialDiagram: diag2, initialThemeSignature: lightTheme.cacheSignature)
        #expect(req1 == req1Copy)
        #expect(req1 != req2)

        // cacheSignature distinguishes accent and muted text overrides.
        let customAccent = HCMermaidTheme(
            isDark: lightTheme.isDark,
            backgroundHex: lightTheme.backgroundHex,
            primaryColorHex: lightTheme.primaryColorHex,
            primaryTextColorHex: lightTheme.primaryTextColorHex,
            primaryBorderColorHex: lightTheme.primaryBorderColorHex,
            secondaryColorHex: lightTheme.secondaryColorHex,
            tertiaryColorHex: lightTheme.tertiaryColorHex,
            lineColorHex: lightTheme.lineColorHex,
            borderColorHex: lightTheme.borderColorHex,
            mutedTextColorHex: "#111111",
            accentColorHex: "#222222"
        )
        #expect(customAccent.cacheSignature != lightTheme.cacheSignature)
    }

    @Test("clearAllCaches fences in-flight account renders, discards page, and serializes disk teardown before new account writes")
    func clearAllCachesEpochFencingAndSerializedDiskTeardown() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var pages: [MockMermaidRenderPage] = []
        var firstRenderStartedCont: CheckedContinuation<Void, Never>?
        var firstRenderPaused = false
        let renderer = HCMermaidRenderer(cacheDirectory: dir, makePage: {
            let page = MockMermaidRenderPage()
            if pages.isEmpty {
                page.onRender = { _ in
                    firstRenderPaused = true
                    firstRenderStartedCont?.resume()
                    firstRenderStartedCont = nil
                }
            }
            pages.append(page)
            return page
        })

        let theme = HCMermaidTheme.default(isDark: false)
        let accountASource = "flowchart LR\n  SecretA --> SecretB"
        let accountBSource = "flowchart LR\n  AccountB --> Done"

        let renderStarted = Task<Void, Never> { @MainActor in
            await withCheckedContinuation { cont in
                if firstRenderPaused { cont.resume() } else { firstRenderStartedCont = cont }
            }
        }
        let accountATask = Task { try await renderer.render(source: accountASource, theme: theme) }
        await renderStarted.value

        // Account teardown while Account A render is in flight: discards page, bumps epoch, wipes disk.
        renderer.clearAllCaches(clearDisk: true)
        #expect(pages[0].discardCalls == 1)

        do {
            _ = try await accountATask.value
            Issue.record("In-flight Account A render should fail when page is discarded on teardown")
        } catch let failure as HCMermaidRenderer.Failure {
            #expect(failure == .unavailable)
        }
        #expect(renderer.cachedDiagram(source: accountASource, theme: theme) == nil)

        // Account B immediately renders and persists; serialized disk wipe must NOT clobber Account B's PNG.
        let diagramB = try await renderer.render(source: accountBSource, theme: theme)
        #expect(diagramB.cgImage.width == 240)
        await renderer.waitForPendingDiskWrites()

        let keyA = HCMermaidRenderer.cacheKey(source: accountASource, theme: theme)
        let keyB = HCMermaidRenderer.cacheKey(source: accountBSource, theme: theme)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(keyA).png").path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(keyB).png").path))
    }

    @Test("WebKit navigation policy confines loads to the exact canonical HTML file on main frame, and PNG codec handles missing/invalid scale safely")
    func navigationPolicyAndPNGCodecEdgeCases() throws {
        let htmlURL = try #require(HCMermaidResources.renderHTMLURL())
        let siblingScript = try #require(HCMermaidResources.mermaidScriptURL())
        let remoteURL = try #require(URL(string: "https://example.com/mermaid-render.html"))

        #expect(WebKitMermaidRenderPage.isAllowedNavigation(url: htmlURL, isMainFrame: true, allowedHTMLURL: htmlURL))
        #expect(!WebKitMermaidRenderPage.isAllowedNavigation(url: htmlURL, isMainFrame: false, allowedHTMLURL: htmlURL))
        #expect(!WebKitMermaidRenderPage.isAllowedNavigation(url: siblingScript, isMainFrame: true, allowedHTMLURL: htmlURL))
        #expect(!WebKitMermaidRenderPage.isAllowedNavigation(url: remoteURL, isMainFrame: true, allowedHTMLURL: htmlURL))
        #expect(!WebKitMermaidRenderPage.isAllowedNavigation(url: nil, isMainFrame: true, allowedHTMLURL: htmlURL))

        // PNG codec safely returns nil for missing file and falls back to 2x scale for non-positive scale.
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let missing = dir.appendingPathComponent("missing.png")
        #expect(HCMermaidPNGCodec.decodePNG(at: missing, scale: 2.0) == nil)

        let diagram = Self.makeTestDiagram(width: 200, height: 100, scale: 2.0)
        let file = dir.appendingPathComponent("fallback-scale.png")
        HCMermaidPNGCodec.writePNG(diagram.cgImage, to: file, directory: dir)
        let decoded = try #require(HCMermaidPNGCodec.decodePNG(at: file, scale: 0))
        #expect(decoded.scale == 2.0)
        #expect(decoded.logicalSize == CGSize(width: 100, height: 50))
    }

    @Test("Zoom geometry fits wide diagrams, avoids upscaling small diagrams, computes 100% scale, and supports 1x-6x range")
    func zoomGeometryAndFittedDisplaySize() {
        // Compact diagram stays 1:1 (not upscaled blurry inside a large sheet).
        let compactFit = HCMermaidZoomGeometry.fittedSize(
            logicalSize: CGSize(width: 240, height: 120),
            in: CGSize(width: 800, height: 600)
        )
        #expect(compactFit == CGSize(width: 240, height: 120))
        #expect(HCMermaidZoomGeometry.actualSizeScale(logicalSize: CGSize(width: 240, height: 120), fittedSize: compactFit) == 1.0)

        // Wide diagram shrinks to fit viewport; 100% actual size scale restores crisp 1:1 readability.
        let wideLogical = CGSize(width: 1600, height: 400)
        let wideFit = HCMermaidZoomGeometry.fittedSize(logicalSize: wideLogical, in: CGSize(width: 800, height: 600))
        #expect(wideFit == CGSize(width: 800, height: 200))
        #expect(HCMermaidZoomGeometry.actualSizeScale(logicalSize: wideLogical, fittedSize: wideFit) == 2.0)
        #expect(HCMermaidZoomGeometry.effectivePercent(zoomScale: 1.0, logicalSize: wideLogical, fittedSize: wideFit) == 50)
        #expect(HCMermaidZoomGeometry.effectivePercent(zoomScale: 2.0, logicalSize: wideLogical, fittedSize: wideFit) == 100)

        // Double tap toggles between zoomed and 1x.
        let zoomIn = HCMermaidZoomGeometry.doubleTapTarget(current: 1.0, logicalSize: wideLogical, fittedSize: wideFit)
        #expect(zoomIn == HCMermaidZoomGeometry.doubleTapScale)
        let zoomOut = HCMermaidZoomGeometry.doubleTapTarget(current: zoomIn, logicalSize: wideLogical, fittedSize: wideFit)
        #expect(zoomOut == 1.0)

        // Inline fitted diagram enforces minimum readable scale so wide charts scroll horizontally.
        let inlineShown = HCMermaidFittedDiagramView.displaySize(
            logicalSize: CGSize(width: 1000, height: 200),
            availableWidth: 320
        )
        #expect(inlineShown.width == 650)
        #expect(inlineShown.height == 130)
    }

    @Test("ChatRowUIStateStore choiceBinding preserves Mermaid display mode across cell reuse")
    func rowUIStatePersistsMermaidMode() {
        let store = ChatRowUIStateStore()
        var local: HCMermaidDisplayMode = .diagram
        let localBinding = Binding(get: { local }, set: { local = $0 })
        let binding = ChatRowUIStateStore.choiceBinding(
            store,
            scope: "msg-42",
            part: HCMermaidParser.stableKey(for: "A-->B", prefix: "mermaid-mode"),
            default: .diagram,
            fallback: localBinding
        )

        #expect(binding.wrappedValue == .diagram)
        binding.wrappedValue = .source
        #expect(binding.wrappedValue == .source)

        // A freshly created cell binding for the same message/part reads `.source` immediately.
        var recycledLocal: HCMermaidDisplayMode = .diagram
        let recycled = ChatRowUIStateStore.choiceBinding(
            store,
            scope: "msg-42",
            part: HCMermaidParser.stableKey(for: "A-->B", prefix: "mermaid-mode"),
            default: .diagram,
            fallback: Binding(get: { recycledLocal }, set: { recycledLocal = $0 })
        )
        #expect(recycled.wrappedValue == .source)

        recycled.wrappedValue = .diagram
        #expect(binding.wrappedValue == .diagram)

        // Fallback binding works when store is nil (outside chat lists).
        var standalone: HCMermaidDisplayMode = .diagram
        let standaloneBinding = ChatRowUIStateStore.choiceBinding(
            nil,
            scope: nil,
            part: "mermaid-mode",
            default: .diagram,
            fallback: Binding(get: { standalone }, set: { standalone = $0 })
        )
        standaloneBinding.wrappedValue = .structure
        #expect(standalone == .structure)
    }

    @Test("clearAllCaches drains queued jobs cleanly without leaking continuations and handles immediate same-key re-request")
    func clearAllCachesDrainsQueuedJobsAndAllowsSameKeyRerequest() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var pages: [MockMermaidRenderPage] = []
        var firstPausedCont: CheckedContinuation<Void, Never>?
        var firstPaused = false
        let renderer = HCMermaidRenderer(cacheDirectory: dir, makePage: {
            let p = MockMermaidRenderPage()
            if pages.isEmpty {
                p.onRender = { call in
                    if call.source == "flowchart LR\n  InFlight --> X" {
                        firstPaused = true
                        firstPausedCont?.resume()
                        firstPausedCont = nil
                    }
                }
            }
            pages.append(p)
            return p
        })

        let theme = HCMermaidTheme.default(isDark: false)
        let inFlightSrc = "flowchart LR\n  InFlight --> X"
        let queuedSrc = "flowchart LR\n  Queued --> Y"

        let started = Task<Void, Never> { @MainActor in
            await withCheckedContinuation { cont in
                if firstPaused { cont.resume() } else { firstPausedCont = cont }
            }
        }
        let inFlightTask = Task { try await renderer.render(source: inFlightSrc, theme: theme) }
        await started.value

        var queuedCont: CheckedContinuation<Void, Never>?
        var isQueued = false
        renderer.onJobQueued = { src in
            if src == queuedSrc {
                isQueued = true
                queuedCont?.resume()
                queuedCont = nil
            }
        }
        let queuedGate = Task<Void, Never> { @MainActor in
            await withCheckedContinuation { cont in
                if isQueued { cont.resume() } else { queuedCont = cont }
            }
        }
        let queuedTask = Task { try await renderer.render(source: queuedSrc, theme: theme) }
        await queuedGate.value

        // Teardown must drain queuedSrc immediately without spinning up WebKit for the old account.
        renderer.clearAllCaches(clearDisk: true)

        do {
            _ = try await inFlightTask.value
            Issue.record("In-flight job should fail on teardown")
        } catch let err as HCMermaidRenderer.Failure {
            #expect(err == .unavailable)
        }
        do {
            _ = try await queuedTask.value
            Issue.record("Queued job should fail immediately on teardown without leaking continuation")
        } catch let err as HCMermaidRenderer.Failure {
            #expect(err == .unavailable)
        }

        // Same key requested under the new epoch succeeds cleanly on a fresh page.
        let fresh = try await renderer.render(source: queuedSrc, theme: theme)
        #expect(fresh.cgImage.width == 240)
        #expect(pages.count == 2)
        #expect(pages[1].renderCalls == [queuedSrc])
    }

    @Test("cancellable: false request completes even when caller task is cancelled")
    func nonCancellableRequestSurvivesCancellation() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var finishRender: (@MainActor (Result<CGRect, HCMermaidRenderer.Failure>) -> Void)?
        var startedCont: CheckedContinuation<Void, Never>?
        let page = MockMermaidRenderPage()
        page.onRender = { call in
            finishRender = call.complete
            startedCont?.resume()
            startedCont = nil
        }

        let renderer = HCMermaidRenderer(cacheDirectory: dir, makePage: { page })
        let theme = HCMermaidTheme.default(isDark: false)
        let source = "flowchart LR\n  Keep --> Going"

        let started = Task<Void, Never> { @MainActor in
            await withCheckedContinuation { cont in
                if finishRender != nil { cont.resume() } else { startedCont = cont }
            }
        }
        let task = Task { try await renderer.render(source: source, theme: theme, cancellable: false) }
        await started.value

        task.cancel()
        finishRender?(.success(CGRect(x: 0, y: 0, width: 240, height: 120)))
        let diagram = try await task.value
        #expect(diagram.cgImage.width == 240)
    }

    @Test("makePage throwing, page.load failure, and page.snapshot failure fail cleanly as retryable without leaking continuations")
    func nonRenderPageFailuresRecoverCleanly() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let theme = HCMermaidTheme.default(isDark: false)

        // 1. makePage throws
        var attempt = 0
        let renderer = HCMermaidRenderer(cacheDirectory: dir, makePage: {
            attempt += 1
            if attempt == 1 { throw HCMermaidRenderer.Failure.unavailable }
            let page = MockMermaidRenderPage()
            if attempt == 2 {
                page.onLoad = { complete in complete(.failure(.unavailable)) }
            } else if attempt == 3 {
                page.onSnapshot = { _, complete in complete(.failure(.unavailable)) }
            }
            return page
        })

        let src = "flowchart LR\n  A --> B"
        for _ in 0..<3 {
            do {
                _ = try await renderer.render(source: src, theme: theme)
                Issue.record("Expected retryable unavailable failure")
            } catch let failure as HCMermaidRenderer.Failure {
                #expect(failure == .unavailable)
                #expect(failure.isRetryable)
            }
        }
        // 4th attempt succeeds on a clean page.
        let recovered = try await renderer.render(source: src, theme: theme)
        #expect(recovered.cgImage.width == 240)
        #expect(attempt == 4)
    }

    // MARK: - Standalone .mmd/.mermaid File Preview & Share Card Mermaid Integration

    @Test("Standalone .mmd/.mermaid file preview resolves loading, loaded, and structure/source failure fallbacks")
    func workspaceMermaidFilePreviewStatesAndClassification() {
        #expect(WorkspaceMermaidPreviewPhase.resolve(hasDiagram: false, failure: nil, hasStructure: true) == .loading)
        #expect(WorkspaceMermaidPreviewPhase.resolve(hasDiagram: true, failure: nil, hasStructure: true) == .loaded)
        #expect(
            WorkspaceMermaidPreviewPhase.resolve(hasDiagram: false, failure: .sourceError("Parse error"), hasStructure: true)
                == .failed(message: "Parse error", fallback: .structure)
        )
        #expect(
            WorkspaceMermaidPreviewPhase.resolve(hasDiagram: false, failure: .timedOut, hasStructure: false)
                == .failed(message: HCMermaidRenderer.Failure.timedOut.message, fallback: .source)
        )

        // send_file attachment with `.mmd` / `.mermaid` resolves to `.mermaid` preview kind.
        let mmdAttachment = MessageAttachment(type: "file", data: "", mimeType: nil, name: "arch.mmd", path: "docs/arch.mmd", size: 512)
        let target = WorkspaceReviewTarget.forFileAttachment(
            mmdAttachment,
            chatJid: "web:w1#agent:s1",
            generation: UUID(),
            fallbackWorkspaceJid: "web:w1",
            fallbackSessionId: "s1"
        )
        #expect(target != nil)
        #expect(WorkspaceFileKind.classify(target?.classificationPath ?? "") == .mermaid)
        #expect(WorkspaceFileKind.mermaid.isTextBased == true)
        #expect(WorkspaceFileKind.isEditable(target?.path ?? "") == false)
    }

    @Test("Share card Mermaid loader skips non-Mermaid replies, pre-renders matching theme, and degrades gracefully on error or timeout")
    func shareCardMermaidPreRenderingAndFallback() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let appPalette = HappyClawPalette(scheme: .orange, isDark: true, useAnthropicSerif: false)
        let darkCardTheme = HCShareCardTheme(appPalette: appPalette, dark: true)

        // 1. Non-Mermaid replies incur zero renderer work.
        var pagesCreated = 0
        let idleRenderer = HCMermaidRenderer(cacheDirectory: dir, makePage: {
            pagesCreated += 1
            return MockMermaidRenderPage()
        })
        let plainBlocks = MarkdownReader.parse("普通文本\n\n```swift\nlet x = 1\n```")
        let empty = await HCShareCardMermaidLoader.load(blocks: plainBlocks, theme: darkCardTheme, style: .wide, renderer: idleRenderer)
        #expect(empty.isEmpty)
        #expect(pagesCreated == 0)

        // 2. Mixed valid + broken Mermaid blocks: valid renders with matching dark theme, broken omits entry so card falls back to source.
        var observedThemes: [HCMermaidTheme] = []
        let page = MockMermaidRenderPage()
        page.onRender = { call in
            observedThemes.append(call.theme)
            if call.source.contains("BROKEN") {
                call.complete(.failure(.sourceError("Syntax error")))
            } else {
                call.complete(.success(CGRect(x: 0, y: 0, width: 320, height: 160)))
            }
        }
        let neverTimeout = ManualClock()
        let renderer = HCMermaidRenderer(cacheDirectory: dir, makePage: { page }, sleep: { try await neverTimeout.sleep($0) })
        let content = """
        架构总览：

        ```mermaid
        flowchart LR
          Client --> Server
        ```

        ```mermaid
        BROKEN ???
        ```
        """
        let blocks = MarkdownReader.parse(content)
        let requests = HCShareCardMermaidLoader.mermaidRequests(in: blocks)
        #expect(requests.count == 2)

        let rendered = await HCShareCardMermaidLoader.load(
            blocks: blocks,
            theme: darkCardTheme,
            style: .wide,
            renderer: renderer,
            sleep: { try await neverTimeout.sleep($0) }
        )
        #expect(rendered.count == 1)
        #expect(rendered[requests[0].id] != nil)
        #expect(rendered[requests[1].id] == nil)
        #expect(observedThemes.first == HCMermaidTheme.from(tokens: darkCardTheme.tokens))

        // 3. HCShareCardDocument embeds pre-rendered diagram (skipping source highlight for it) while keeping fallback codeText for the failed block.
        let header = HCShareCardHeader(title: "HappyClaw", subtitle: "Workspace", timestamp: "10:00", model: nil)
        let document = HCShareCardDocument.make(
            content: content,
            header: header,
            theme: darkCardTheme,
            style: .wide,
            images: [:],
            mermaidDiagrams: rendered
        )
        #expect(document.mermaidDiagrams[requests[0].id] != nil)
        #expect(document.codeText[requests[0].id] == nil)
        #expect(document.mermaidDiagrams[requests[1].id] == nil)
        #expect(document.codeText[requests[1].id] != nil)

        // Export PNG end-to-end with both rendered Mermaid block and source-fallback Mermaid block.
        let exported = try await HCShareCardExporter.export(document)
        #expect(!exported.png.isEmpty)
        #expect(exported.plan.pixelWidth > 0 && exported.plan.pixelHeight > 0)

        // 4. Timeout guard omits stalled Mermaid block cleanly without hanging export.
        let clock = ManualClock()
        let slowTask = Task {
            await HCShareCardMermaidLoader.load(
                [HCShareCardMermaidLoader.Request(id: 99, source: "flowchart TD\n A-->B")],
                timeout: .seconds(5),
                sleep: { try await clock.sleep($0) },
                renderOne: { _ in
                    // Suspend until cancelled by watchdog.
                    let innerClock = ManualClock()
                    try? await innerClock.sleep(.seconds(60))
                    return nil
                }
            )
        }
        await clock.waitUntilArmed()
        clock.fireAll()
        let timedOutResult = await slowTask.value
        #expect(timedOutResult.isEmpty)

        // 5. Wide pre-rendered Mermaid diagram widens `.wide` card while keeping `.phone` at 390pt.
        let wideDiag = Self.makeTestDiagram(width: 2000, height: 400, scale: 2.0) // 1000 x 200 logical pt
        let wideContent = "```mermaid\nflowchart LR\n  A --> B\n```"
        let wideBlocks = MarkdownReader.parse(wideContent)
        let wideBlockID = try #require(HCShareCardMermaidLoader.mermaidRequests(in: wideBlocks).first?.id)
        let wideDoc = HCShareCardDocument.make(
            content: wideContent,
            header: header,
            theme: darkCardTheme,
            style: .wide,
            images: [:],
            mermaidDiagrams: [wideBlockID: wideDiag]
        )
        let phoneDoc = HCShareCardDocument.make(
            content: wideContent,
            header: header,
            theme: darkCardTheme,
            style: .phone,
            images: [:],
            mermaidDiagrams: [wideBlockID: wideDiag]
        )
        #expect(wideDoc.cardWidth > HCShareCardLayout.defaultWidth)
        #expect(phoneDoc.cardWidth == HCShareCardLayout.phoneWidth)

        // 6. loadUnlessCancelled drops result if caller task was cancelled.
        let cancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await HCShareCardMermaidLoader.loadUnlessCancelled {
                [wideBlockID: wideDiag]
            }
        }
        #expect(await cancelledTask.value == nil)

        // 7. MarkdownBlockView exportMode renders cleanly both when memory-cached and when uncached.
        let exportBlock = MarkdownBlock.codeBlock(id: 1, language: "mermaid", code: "flowchart LR\n  Export --> OK")
        let fallbackSize = HCShareCardMeasure.size(
            of: MarkdownBlockView(
                block: exportBlock,
                sealed: true,
                allowSelection: false,
                exportMode: true,
                browserURL: nil
            ).environment(\.hcPalette, appPalette),
            width: 360
        )
        #expect(fallbackSize.width > 0 && fallbackSize.height > 0)
    }
}
