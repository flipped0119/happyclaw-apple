import CoreGraphics
import Foundation
import HappyClawCore
import HappyClawDesignSystem
import JavaScriptCore
import SwiftUI
import Testing
@testable import HappyClawChatUI

#if canImport(UIKit)
import UIKit
#endif

@Suite("Offline KaTeX math renderer, zero-network security, bounded cache & inline baseline")
@MainActor
struct KaTeXMathRendererTests {

    // MARK: - Helpers

    private static func makeTempCacheDir() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-katex-tests-\(UUID().uuidString)", isDirectory: true)
    }

    private static func makeTestFormula(
        width: Int = 120,
        height: Int = 48,
        scale: CGFloat = 2.0,
        baselineFromBottom: CGFloat = 6.0,
        preservesOriginalColors: Bool = false
    ) throws -> HCKaTeXRenderedFormula {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1.0)
        ctx.fill(CGRect(x: 4, y: 4, width: max(1, width - 8), height: max(1, height - 8)))
        let cg = try #require(ctx.makeImage())
        return HCKaTeXRenderedFormula(
            cgImage: cg,
            logicalSize: CGSize(width: CGFloat(width) / scale, height: CGFloat(height) / scale),
            scale: scale,
            baselineFromBottom: baselineFromBottom,
            preservesOriginalColors: preservesOriginalColors
        )
    }

    /// Deterministic fake clock driven explicitly by tests (zero wall-clock sleeps).
    private final class ManualClock: @unchecked Sendable {
        private let lock = NSLock()
        private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
        private var armedWaiters: [CheckedContinuation<Void, Never>] = []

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
                    let ready = armedWaiters
                    armedWaiters.removeAll()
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
                armedWaiters.append(cont)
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

    @MainActor
    private final class MockKaTeXRenderPage: HCKaTeXRenderPage {
        struct RenderCall {
            let latex: String
            let isDisplay: Bool
            let fontSize: CGFloat
            let isDark: Bool
            let complete: @MainActor (Result<HCKaTeXDrawingMetrics, HCKaTeXRenderer.Failure>) -> Void
        }

        var onTermination: (@MainActor () -> Void)?
        var loadCalls = 0
        var renderCalls: [String] = []
        var snapshotCalls = 0
        var discardCalls = 0

        var onLoad: ((@escaping @MainActor (Result<Void, HCKaTeXRenderer.Failure>) -> Void) -> Void)?
        var onRender: ((RenderCall) -> Void)?
        var onSnapshot: ((HCKaTeXDrawingMetrics, Bool, CGFloat, Bool, @escaping @MainActor (Result<HCKaTeXRenderedFormula, HCKaTeXRenderer.Failure>) -> Void) -> Void)?

        func load(_ complete: @escaping @MainActor (Result<Void, HCKaTeXRenderer.Failure>) -> Void) {
            loadCalls += 1
            if let onLoad {
                onLoad(complete)
            } else {
                complete(.success(()))
            }
        }

        func render(
            latex: String,
            isDisplay: Bool,
            fontSize: CGFloat,
            isDark: Bool,
            maxWidth: CGFloat,
            completion: @escaping @MainActor (Result<HCKaTeXDrawingMetrics, HCKaTeXRenderer.Failure>) -> Void
        ) {
            renderCalls.append(latex)
            if let onRender {
                onRender(RenderCall(latex: latex, isDisplay: isDisplay, fontSize: fontSize, isDark: isDark, complete: completion))
            } else {
                let line: HCKaTeXDrawingMetrics.Line? = isDisplay ? nil : .init(baseline: 80, top: 68, bottom: 84)
                completion(.success(HCKaTeXDrawingMetrics(rect: CGRect(x: 64, y: 64, width: 60, height: 24), line: line)))
            }
        }

        func snapshot(
            metrics: HCKaTeXDrawingMetrics,
            isDisplay: Bool,
            targetScale: CGFloat,
            preservesOriginalColors: Bool,
            completion: @escaping @MainActor (Result<HCKaTeXRenderedFormula, HCKaTeXRenderer.Failure>) -> Void
        ) {
            snapshotCalls += 1
            if let onSnapshot {
                onSnapshot(metrics, isDisplay, targetScale, preservesOriginalColors, completion)
            } else if let formula = try? KaTeXMathRendererTests.makeTestFormula(
                scale: targetScale,
                baselineFromBottom: isDisplay ? 0 : 6.0,
                preservesOriginalColors: preservesOriginalColors
            ) {
                completion(.success(formula))
            } else {
                completion(.failure(.unavailable))
            }
        }

        func discard() {
            discardCalls += 1
        }
    }

    // MARK: - 1. Offline Resources, CSP, Scheme Allowlist & Security

    @Test("Bundled offline KaTeX resources exist with MIT license, strict zero-network CSP, trust: false, and embedded WOFF2 fonts")
    func katexBundledResourcesAndSecurityPolicy() throws {
        let htmlURL = try #require(HCKaTeXResources.renderHTMLURL())
        let bridgeURL = try #require(HCKaTeXResources.renderScriptURL())
        let katexJSURL = try #require(HCKaTeXResources.katexScriptURL())
        let katexCSSURL = try #require(HCKaTeXResources.katexStylesheetURL())
        let licenseURL = try #require(HCKaTeXResources.licenseURL())

        for url in [htmlURL, bridgeURL, katexJSURL, katexCSSURL, licenseURL] {
            #expect(FileManager.default.fileExists(atPath: url.path))
        }

        let license = try String(contentsOf: licenseURL, encoding: .utf8)
        #expect(license.contains("MIT License"))
        #expect(license.contains("Khan Academy"))

        let html = try String(contentsOf: htmlURL, encoding: .utf8)
        #expect(html.contains("default-src 'none'"))
        #expect(html.contains("script-src 'self'"))
        #expect(html.contains("font-src data:"))
        #expect(html.contains("connect-src 'none'"))
        #expect(html.contains("frame-src 'none'"))
        #expect(html.contains("object-src 'none'"))
        #expect(!html.contains("http://") && !html.contains("https://"))

        let bridge = try String(contentsOf: bridgeURL, encoding: .utf8)
        #expect(bridge.contains("renderToString"))
        #expect(bridge.contains("trust: false"))
        #expect(bridge.contains("maxSize:"))
        #expect(bridge.contains("maxExpand:"))
        #expect(bridge.contains("macros: {}"))
        #expect(!bridge.contains("http://") && !bridge.contains("https://"))

        // Bundled CSS embeds WOFF2 fonts as data URIs with zero external/CDN URLs.
        let css = try String(contentsOf: katexCSSURL, encoding: .utf8)
        #expect(css.contains("data:font/woff2;base64,"))
        #expect(!css.contains("http://") && !css.contains("https://"))
        #expect(!css.contains("url(fonts/"))
    }

    @Test("WKURLSchemeHandler allowlist and navigation policy block external URLs, subframes, and path traversal")
    func katexZeroNetworkSchemeAndNavigationConfinement() throws {
        // Allowlisted bundle assets resolve cleanly
        for path in ["/katex-render.html", "/katex-render.js", "/katex.min.js", "/katex.min.css"] {
            let url = try #require(URL(string: "happyclaw-katex://bundle\(path)"))
            let resolved = HCKaTeXBundleSchemeHandler.resolveResource(for: url)
            #expect(resolved != nil, "Expected allowlisted path \(path) to resolve")
        }

        // Foreign hosts, external schemes, traversal, query strings, and unlisted files are rejected
        let forbiddenSchemeURLs = [
            "https://cdn.jsdelivr.net/npm/katex/katex.min.js",
            "http://example.com/katex.min.js",
            "file:///etc/passwd",
            "happyclaw-katex://evil.com/katex-render.html",
            "happyclaw-katex://bundle/../Mermaid/mermaid.min.js",
            "happyclaw-katex://bundle/katex-render.html?x=1",
            "happyclaw-katex://bundle/KaTeX-LICENSE.txt",
            "happyclaw-katex://bundle/unknown.js",
        ]
        for raw in forbiddenSchemeURLs {
            if let url = URL(string: raw) {
                #expect(HCKaTeXBundleSchemeHandler.resolveResource(for: url) == nil, "Must reject \(raw)")
            }
        }

        // Navigation confinement permits ONLY main-frame entry URL
        let entry = try #require(HCKaTeXBundleSchemeHandler.entryURL())
        #expect(WebKitKaTeXRenderPage.isAllowedNavigation(url: entry, isMainFrame: true))
        #expect(!WebKitKaTeXRenderPage.isAllowedNavigation(url: entry, isMainFrame: false))
        #expect(!WebKitKaTeXRenderPage.isAllowedNavigation(url: URL(string: "https://example.com"), isMainFrame: true))
        #expect(!WebKitKaTeXRenderPage.isAllowedNavigation(url: URL(string: "happyclaw-katex://bundle/katex.min.js"), isMainFrame: true))
        #expect(!WebKitKaTeXRenderPage.isAllowedNavigation(url: URL(string: "javascript:alert(1)"), isMainFrame: true))
        #expect(!WebKitKaTeXRenderPage.isAllowedNavigation(url: nil, isMainFrame: true))
    }

    // MARK: - 2. Cache Keys, Bounded NSCache, Memory Warning & Disk Metadata

    @Test("Cache key distinguishes latex, display mode, font size, appearance, and scale while normalizing delimiters")
    func katexCacheKeyNormalizationAndDimensions() {
        let base = HCKaTeXRenderer.cacheKey(latex: "\\frac{a}{b}", isDisplay: false, fontSize: 17, isDark: false, scale: 2)
        #expect(base == HCKaTeXRenderer.cacheKey(latex: "$\\frac{a}{b}$", isDisplay: false, fontSize: 17, isDark: false, scale: 2))
        #expect(base == HCKaTeXRenderer.cacheKey(latex: "\\(\\frac{a}{b}\\)", isDisplay: false, fontSize: 17, isDark: false, scale: 2))
        #expect(base != HCKaTeXRenderer.cacheKey(latex: "\\frac{a}{b}", isDisplay: true, fontSize: 17, isDark: false, scale: 2))
        #expect(base != HCKaTeXRenderer.cacheKey(latex: "\\frac{a}{b}", isDisplay: false, fontSize: 20, isDark: false, scale: 2))
        #expect(base != HCKaTeXRenderer.cacheKey(latex: "\\frac{a}{b}", isDisplay: false, fontSize: 17, isDark: true, scale: 2))
        #expect(base != HCKaTeXRenderer.cacheKey(latex: "\\frac{a}{b}", isDisplay: false, fontSize: 17, isDark: false, scale: 3))

        #expect(HCLaTeXMathFormatter.stripDelimiters("$$ \\sum_{i=1}^n i $$") == "\\sum_{i=1}^n i")
        #expect(HCLaTeXMathFormatter.stripDelimiters("\\[ \\binom{n}{k} \\]") == "\\binom{n}{k}")
    }

    @Test("Renderer configures bounded NSCache limits, evicts on memory warning, and preserves baseline metadata on disk")
    func katexBoundedCacheMemoryWarningAndDiskRoundTrip() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let page = MockKaTeXRenderPage()
        let renderer = HCKaTeXRenderer(
            memoryCountLimit: 64,
            memoryCostLimit: 4 * 1024 * 1024,
            cacheDirectory: dir,
            makePage: { page },
            observeMemoryWarnings: false
        )
        #expect(renderer.memoryCacheCountLimit == 64)
        #expect(renderer.memoryCacheTotalCostLimit == 4 * 1024 * 1024)

        let rendered = try await renderer.render(latex: "\\sum_{i=1}^n i^2", isDisplay: false, fontSize: 17, isDark: false, scale: 2)
        #expect(rendered.baselineFromBottom == 6.0)
        #expect(renderer.cachedFormula(latex: "\\sum_{i=1}^n i^2", isDisplay: false, fontSize: 17, isDark: false, scale: 2) != nil)
        await renderer.waitForPendingDiskWrites()

        // Memory warning evicts in-memory cache and discards idle WebKit page
        renderer.handleMemoryWarning()
        #expect(renderer.cachedFormula(latex: "\\sum_{i=1}^n i^2", isDisplay: false, fontSize: 17, isDark: false, scale: 2) == nil)
        #expect(page.discardCalls == 1)

        // A second renderer with an unavailable WebKit page reloads the PNG from disk with its exact baseline
        let diskOnlyRenderer = HCKaTeXRenderer(
            cacheDirectory: dir,
            makePage: { throw HCKaTeXRenderer.Failure.unavailable },
            observeMemoryWarnings: false
        )
        let reloaded = try await diskOnlyRenderer.render(latex: "\\sum_{i=1}^n i^2", isDisplay: false, fontSize: 17, isDark: false, scale: 2)
        #expect(reloaded.logicalSize == rendered.logicalSize)
        #expect(abs(reloaded.baselineFromBottom - 6.0) < 0.01)
    }

    @Test("clearAllCaches fences in-flight and queued renders, discards page, wipes disk, and serializes before new account writes")
    func katexClearAllCachesFencesInFlightAndSerializesDiskTeardown() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var pages: [MockKaTeXRenderPage] = []
        var firstRenderStartedCont: CheckedContinuation<Void, Never>?
        var firstRenderPaused = false
        let renderer = HCKaTeXRenderer(
            cacheDirectory: dir,
            makePage: {
                let page = MockKaTeXRenderPage()
                if pages.isEmpty {
                    page.onRender = { _ in
                        firstRenderPaused = true
                        firstRenderStartedCont?.resume()
                        firstRenderStartedCont = nil
                    }
                }
                pages.append(page)
                return page
            },
            observeMemoryWarnings: false
        )

        let accountAFormula = "\\text{secret-account-a} + \\frac{1}{2}"
        let accountAQueued = "\\text{queued-account-a} + x^2"
        let accountBFormula = "\\text{account-b} + \\sqrt{2}"

        let renderStarted = Task<Void, Never> { @MainActor in
            await withCheckedContinuation { cont in
                if firstRenderPaused { cont.resume() } else { firstRenderStartedCont = cont }
            }
        }
        let accountATask = Task {
            try await renderer.render(latex: accountAFormula, isDisplay: false, fontSize: 17, isDark: false, scale: 2)
        }
        await renderStarted.value

        var queuedContinuation: CheckedContinuation<Void, Never>?
        var queuedObserved = false
        renderer.onJobQueued = { normalized in
            if normalized == accountAQueued {
                queuedObserved = true
                queuedContinuation?.resume()
                queuedContinuation = nil
            }
        }
        let queuedReady = Task<Void, Never> { @MainActor in
            await withCheckedContinuation { cont in
                if queuedObserved { cont.resume() } else { queuedContinuation = cont }
            }
        }
        let queuedTask = Task {
            try await renderer.render(latex: accountAQueued, isDisplay: false, fontSize: 17, isDark: false, scale: 2)
        }
        await queuedReady.value
        renderer.onJobQueued = nil

        // Account teardown while Account A is mid-render and another formula is queued.
        renderer.clearAllCaches(clearDisk: true)
        #expect(pages.count == 1)
        #expect(pages[0].discardCalls == 1)

        do {
            _ = try await accountATask.value
            Issue.record("In-flight Account A formula render must fail when page is discarded on teardown")
        } catch let failure as HCKaTeXRenderer.Failure {
            #expect(failure == .unavailable)
        }
        do {
            _ = try await queuedTask.value
            Issue.record("Queued Account A formula render must fail when cleared on teardown")
        } catch let failure as HCKaTeXRenderer.Failure {
            #expect(failure == .unavailable)
        }
        #expect(renderer.cachedFormula(latex: accountAFormula, isDisplay: false, fontSize: 17, isDark: false, scale: 2) == nil)
        #expect(renderer.cachedFormula(latex: accountAQueued, isDisplay: false, fontSize: 17, isDark: false, scale: 2) == nil)

        // Account B immediately renders and persists; serialized disk wipe must NOT clobber Account B's PNG.
        let formulaB = try await renderer.render(latex: accountBFormula, isDisplay: false, fontSize: 17, isDark: false, scale: 2)
        #expect(formulaB.logicalSize.width > 0)
        await renderer.waitForPendingDiskWrites()

        let keyA = HCKaTeXRenderer.cacheKey(latex: accountAFormula, isDisplay: false, fontSize: 17, isDark: false, scale: 2)
        let keyB = HCKaTeXRenderer.cacheKey(latex: accountBFormula, isDisplay: false, fontSize: 17, isDark: false, scale: 2)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(keyA).png").path))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(keyB).png").path))
    }

    @Test("prewarmBatch stops immediately when account teardown occurs between formulas without recreating WebKit page or disk cache")
    func katexPrewarmBatchStopsOnTeardownBetweenFormulas() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        var pagesCreated = 0
        var renderHistory: [String] = []
        var rendererRef: HCKaTeXRenderer?
        let renderer = HCKaTeXRenderer(
            cacheDirectory: dir,
            makePage: {
                pagesCreated += 1
                let page = MockKaTeXRenderPage()
                page.onRender = { call in
                    renderHistory.append(call.latex)
                    // Simulate sign-out tearing down caches mid-first-formula before second formula runs.
                    if call.latex == "a_1" {
                        rendererRef?.clearAllCaches(clearDisk: true)
                    } else {
                        call.complete(.success(.init(rect: CGRect(x: 64, y: 64, width: 40, height: 22), line: .init(baseline: 80, top: 68, bottom: 84))))
                    }
                }
                return page
            },
            observeMemoryWarnings: false
        )
        rendererRef = renderer

        let result = await renderer.prewarmBatch(
            [("a_1", 17), ("a_2", 17)],
            isDisplay: false,
            isDark: false,
            scale: 2
        )
        await renderer.waitForPendingDiskWrites()

        // Batch must abort with nil after teardown, never submit a_2, never create a 2nd page, and leave disk clean.
        #expect(result == nil)
        #expect(renderHistory == ["a_1"])
        #expect(pagesCreated == 1)
        #expect(renderer.cachedFormula(latex: "a_2", isDisplay: false, fontSize: 17, isDark: false, scale: 2) == nil)
        #expect(!FileManager.default.fileExists(atPath: dir.path))
    }

    // MARK: - 3. Coalescing, Cancellation, Timeout, Crash Recovery & Fallback

    @Test("Concurrent requests coalesce, streaming skips rendering, invalid LaTeX caches failure, and oversized input fails fast")
    func katexCoalescingStreamingFailureAndBudgetGuards() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let page = MockKaTeXRenderPage()
        var pendingRender: (@MainActor (Result<HCKaTeXDrawingMetrics, HCKaTeXRenderer.Failure>) -> Void)?
        page.onRender = { call in
            if call.latex == "\\invalid{" {
                call.complete(.failure(.sourceError("KaTeX parse error")))
                return
            }
            pendingRender = call.complete
        }

        let renderer = HCKaTeXRenderer(cacheDirectory: dir, makePage: { page }, observeMemoryWarnings: false)

        // Streaming guard skips WebKit completely
        let streaming = try await renderer.renderIfReady(latex: "x^2", isStreaming: true, isDisplay: true, fontSize: 18, isDark: false)
        #expect(streaming == nil)
        #expect(page.renderCalls.isEmpty)

        // Coalescing two concurrent waiters for the exact same formula
        let t1 = Task { try await renderer.render(latex: "\\binom{n}{k}", isDisplay: false, fontSize: 17, isDark: false) }
        let t2 = Task { try await renderer.render(latex: "\\binom{n}{k}", isDisplay: false, fontSize: 17, isDark: false) }
        while pendingRender == nil { await Task.yield() }
        #expect(page.renderCalls == ["\\binom{n}{k}"])
        pendingRender?(.success(.init(rect: CGRect(x: 64, y: 64, width: 40, height: 22), line: .init(baseline: 80, top: 68, bottom: 84))))
        let f1 = try await t1.value
        let f2 = try await t2.value
        #expect(f1.logicalSize == f2.logicalSize)
        #expect(page.renderCalls.count == 1)

        // Invalid LaTeX caches non-retryable sourceError without re-invoking WebKit
        do {
            _ = try await renderer.render(latex: "\\invalid{", isDisplay: true, fontSize: 18, isDark: false)
            Issue.record("Expected sourceError")
        } catch let err as HCKaTeXRenderer.Failure {
            #expect(err.kind == .sourceError)
            #expect(!err.isRetryable)
        }
        #expect(renderer.cachedFailure(latex: "\\invalid{", isDisplay: true, fontSize: 18, isDark: false)?.kind == .sourceError)
        let callsAfterFirstError = page.renderCalls.count
        do {
            _ = try await renderer.render(latex: "\\invalid{", isDisplay: true, fontSize: 18, isDark: false)
            Issue.record("Expected cached sourceError")
        } catch let err as HCKaTeXRenderer.Failure {
            #expect(err.kind == .sourceError)
        }
        #expect(page.renderCalls.count == callsAfterFirstError)

        // Oversized formula fails fast before touching WebKit
        let huge = String(repeating: "x+", count: 3_000)
        do {
            _ = try await renderer.render(latex: huge, isDisplay: true, fontSize: 18, isDark: false)
            Issue.record("Expected oversized sourceError")
        } catch let err as HCKaTeXRenderer.Failure {
            #expect(err.kind == .sourceError)
        }
        #expect(page.renderCalls.count == callsAfterFirstError)
    }

    @Test("Timeout discards stuck page deterministically and WebContent crash recovers transparently once")
    func katexTimeoutAndCrashRecovery() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1. Timeout via ManualClock
        let clock = ManualClock()
        let hungPage = MockKaTeXRenderPage()
        hungPage.onRender = { _ in /* intentionally never completes */ }
        let timeoutRenderer = HCKaTeXRenderer(
            timeout: .seconds(5),
            cacheDirectory: dir,
            makePage: { hungPage },
            sleep: { try await clock.sleep($0) },
            observeMemoryWarnings: false
        )
        let timedOutTask = Task {
            try await timeoutRenderer.render(latex: "\\mathcal{O}(n)", isDisplay: false, fontSize: 17, isDark: false)
        }
        await clock.waitUntilArmed()
        clock.fireAll()
        do {
            _ = try await timedOutTask.value
            Issue.record("Expected timedOut failure")
        } catch let err as HCKaTeXRenderer.Failure {
            #expect(err.kind == .timedOut)
            #expect(err.isRetryable)
        }
        #expect(hungPage.discardCalls == 1)

        // 2. WebContent crash mid-render recovers cleanly on retry with a fresh page
        var createdPages: [MockKaTeXRenderPage] = []
        let recoveryRenderer = HCKaTeXRenderer(
            cacheDirectory: Self.makeTempCacheDir(),
            makePage: {
                let p = MockKaTeXRenderPage()
                if createdPages.isEmpty {
                    p.onRender = { [weak p] _ in
                        p?.onTermination?()
                    }
                }
                createdPages.append(p)
                return p
            },
            observeMemoryWarnings: false
        )
        let recovered = try await recoveryRenderer.render(
            latex: "\\begin{pmatrix} 1 & 2 \\\\ 3 & 4 \\end{pmatrix}",
            isDisplay: true,
            fontSize: 18,
            isDark: true
        )
        #expect(createdPages.count == 2)
        #expect(createdPages[0].discardCalls == 1)
        #expect(recovered.logicalSize.width > 0)
    }

    // MARK: - 4. Inline Cropping, Metrics Parsing, Registry & NativeProse Baseline

    @Test("Inline cropper preserves TeX box, ink, and baseline rows and metrics parser validates 4/7 tuples")
    func katexInlineCroppingAndMetricsParsing() throws {
        let rect = CGRect(x: 64, y: 64, width: 20, height: 24)
        let line = HCKaTeXDrawingMetrics.Line(baseline: 80, top: 68.4, bottom: 82.6)
        #expect(HCKaTeXInlineCropper.rows(pixelHeight: 72, rect: rect, line: line, ink: 12 ... 56)
                == .init(top: 12, bottom: 57, baselinePixelsFromBottom: 9))
        #expect(HCKaTeXInlineCropper.rows(pixelHeight: 72, rect: rect, line: line, ink: nil)
                == .init(top: 13, bottom: 56, baselinePixelsFromBottom: 8))
        // Superscript-only above baseline still retains baseline row with 0 depth
        let raised = HCKaTeXDrawingMetrics.Line(baseline: 80, top: 70, bottom: 76)
        #expect(HCKaTeXInlineCropper.rows(pixelHeight: 72, rect: rect, line: raised, ink: 18 ... 35)
                == .init(top: 18, bottom: 48, baselinePixelsFromBottom: 0))
        #expect(HCKaTeXInlineCropper.rows(pixelHeight: 0, rect: rect, line: line, ink: nil) == nil)

        // Metrics parsing
        let display = try WebKitKaTeXRenderPage.parseMetrics(from: [64, 64, 120, 40] as [NSNumber], isDisplay: true).get()
        #expect(display.rect == CGRect(x: 64, y: 64, width: 120, height: 40))
        #expect(display.line == nil)

        let inline = try WebKitKaTeXRenderPage.parseMetrics(from: [64, 64, 20, 24, 80, 68.4, 82.6] as [NSNumber], isDisplay: false).get()
        #expect(inline.line == line)
        #expect((try? WebKitKaTeXRenderPage.parseMetrics(from: [64, 64, 20, 24] as [NSNumber], isDisplay: false).get()) == nil)

        let err = WebKitKaTeXRenderPage.parseMetrics(from: ["sourceError": "ParseError: Unexpected end"], isDisplay: true)
        if case let .failure(failure) = err {
            #expect(failure.kind == .sourceError)
            #expect(failure.message.contains("Unexpected end"))
        } else {
            Issue.record("Expected sourceError")
        }

        // Oversized equations exceeding maxWidth or maxHeight are rejected with sourceError instead of silently cropped
        let oversizedW = WebKitKaTeXRenderPage.parseMetrics(
            from: [64, 64, 2500, 80] as [NSNumber],
            isDisplay: true,
            maxWidth: 2048
        )
        if case let .failure(failure) = oversizedW {
            #expect(failure.kind == .sourceError)
            #expect(!failure.isRetryable)
        } else {
            Issue.record("Expected oversized width to fail with sourceError rather than silently cropping")
        }
        let oversizedH = WebKitKaTeXRenderPage.parseMetrics(
            from: [64, 64, 200, 5000] as [NSNumber],
            isDisplay: true,
            maxWidth: 2048
        )
        if case let .failure(failure) = oversizedH {
            #expect(failure.kind == .sourceError)
        } else {
            Issue.record("Expected oversized height to fail with sourceError rather than silently cropping")
        }
    }

    @Test("Inline width fit policy preserves 1:1 when fitting, scales gently within threshold, and falls back to wrapping text when much wider than column")
    func katexInlineWidthFitAndOverflowFallbackPolicy() throws {
        // 400pt wide inline formula (800px @ 2x), baseline 8pt
        let wide = try Self.makeTestFormula(width: 800, height: 48, scale: 2.0, baselineFromBottom: 8.0)

        // Column >= 400pt: kept 1:1
        let exact = try #require(HCKaTeXInlineFitPolicy.fitted(wide, maxWidth: 420))
        #expect(exact.logicalSize.width == 400)
        #expect(exact.baselineFromBottom == 8.0)

        // Column 360pt (scale = 0.90 >= 0.82): scaled cleanly with proportional baseline
        let gentle = try #require(HCKaTeXInlineFitPolicy.fitted(wide, maxWidth: 360))
        #expect(abs(gentle.logicalSize.width - 360) < 0.01)
        #expect(abs(gentle.baselineFromBottom - 7.2) < 0.01)
        #expect(gentle.scale > wide.scale)

        // Narrow phone column 300pt (scale = 0.75 < 0.82): returns nil so caller degrades to wrapping text without clipping
        #expect(HCKaTeXInlineFitPolicy.fitted(wide, maxWidth: 300) == nil)
    }

    @Test("SwiftUI baseline shift registry disambiguates equal-size formulas with distinct baseline depths")
    func katexInlineBaselineRegistryDisambiguation() throws {
        HCInlineFormulaBaselineRegistry.resetForTests()
        defer { HCInlineFormulaBaselineRegistry.resetForTests() }

        let a = try Self.makeTestFormula(width: 93, height: 45, scale: 3.0, baselineFromBottom: 3.0)
        let b = try Self.makeTestFormula(width: 93, height: 45, scale: 3.0, baselineFromBottom: 6.0)
        let c = try Self.makeTestFormula(width: 93, height: 45, scale: 3.0, baselineFromBottom: 0.0)
        _ = HCInlineFormulaBaselineRegistry.inlineImage(for: a, fontSize: 17)
        _ = HCInlineFormulaBaselineRegistry.inlineImage(for: b, fontSize: 17)
        _ = HCInlineFormulaBaselineRegistry.inlineImage(for: c, fontSize: 17)

        #expect(HCInlineFormulaBaselineRegistry.shift(width: 93.0 / 3.0, height: 45.0 / 3.0) == 3.0)
        #expect(HCInlineFormulaBaselineRegistry.shift(width: 94.0 / 3.0, height: 45.0 / 3.0) == 6.0)
        // Zero-baseline formula widens to avoid inheriting a same-size formula's positive shift
        #expect(HCInlineFormulaBaselineRegistry.shift(width: 95.0 / 3.0, height: 45.0 / 3.0) == 0.0)
        #expect(HCInlineFormulaBaselineRegistry.shift(width: 96.0 / 3.0, height: 45.0 / 3.0) == nil)

        // Session teardown via HCMermaidRenderer.shared cascades to clear shared KaTeX baseline registry
        HCMermaidRenderer.shared.clearAllCaches(clearDisk: false)
        #expect(HCInlineFormulaBaselineRegistry.deepestRecordedShift == 0)
        #expect(HCInlineFormulaBaselineRegistry.shift(width: 93.0 / 3.0, height: 45.0 / 3.0) == nil)
    }

    @Test("Bundled katex.min.js renders complex formulas, rejects invalid LaTeX & macro DoS, and neutralizes XSS via trust: false")
    func katexEngineRenderToStringFormulasAndSecurity() throws {
        let katexJSURL = try #require(HCKaTeXResources.katexScriptURL())
        let source = try String(contentsOf: katexJSURL, encoding: .utf8)
        let ctx = try #require(JSContext())
        var jsException: String?
        ctx.exceptionHandler = { _, exc in jsException = exc?.toString() }
        ctx.evaluateScript("var window = this; var self = this;")
        ctx.evaluateScript(source)
        #expect(jsException == nil, "Unexpected JS exception loading katex.min.js: \(jsException ?? "")")

        func render(_ tex: String, display: Bool) -> (html: String?, error: String?) {
            ctx.setObject(tex, forKeyedSubscript: "HC_TEX" as NSString)
            ctx.setObject(display, forKeyedSubscript: "HC_DISPLAY" as NSString)
            let script = """
            (function() {
              try {
                var html = katex.renderToString(HC_TEX, {
                  displayMode: HC_DISPLAY,
                  throwOnError: true,
                  output: "html",
                  strict: "ignore",
                  trust: false,
                  maxSize: 100,
                  maxExpand: 500,
                  macros: {}
                });
                return { html: html, error: null };
              } catch (e) {
                return { html: null, error: e && e.message ? e.message : String(e) };
              }
            })()
            """
            let val = ctx.evaluateScript(script)
            let dict = val?.toDictionary() as? [String: Any]
            return (dict?["html"] as? String, dict?["error"] as? String)
        }

        // Display & inline complex formulas render valid KaTeX HTML
        let validFormulas: [(String, Bool)] = [
            ("\\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}", true),
            ("\\begin{pmatrix} a_{11} & a_{12} \\\\ a_{21} & a_{22} \\end{pmatrix}", true),
            ("\\sum_{i=1}^{n} \\binom{n}{i} x^i = (1+x)^n", true),
            ("\\frac{a+b}{c+d}", false),
            ("\\binom{n}{k} \\cdot \\mathcal{O}(n \\log n)", false),
        ]
        for (tex, display) in validFormulas {
            let res = render(tex, display: display)
            let html = try #require(res.html, "Expected KaTeX HTML for \(tex), got error: \(res.error ?? "nil")")
            #expect(html.contains("katex-html"))
            #expect(res.error == nil)
        }

        // Invalid LaTeX fails cleanly with ParseError
        let invalid = render("\\frac{1}{", display: true)
        #expect(invalid.html == nil)
        #expect(invalid.error != nil)

        // Recursive macro expansion DoS is stopped by maxExpand: 500
        let dos = render("\\def\\a{\\a}\\a", display: false)
        #expect(dos.html == nil)
        #expect(dos.error?.localizedCaseInsensitiveContains("expansion") == true)

        // trust: false blocks active HTML/JS injection across \href, \url, \htmlStyle, and \includegraphics
        let xssPayloads = [
            "\\href{javascript:alert(1)}{click}",
            "\\url{https://evil.example/payload}",
            "\\htmlStyle{background:url(https://evil.example/track.png)}{x}",
            "\\includegraphics{https://evil.example/x.png}",
        ]
        for payload in xssPayloads {
            let res = render(payload, display: false)
            if let html = res.html {
                #expect(!html.contains("<a "), "Must not emit anchor tag for \(payload)")
                #expect(!html.contains("href="), "Must not emit href for \(payload)")
                #expect(!html.contains("javascript:"), "Must not emit javascript: for \(payload)")
                #expect(!html.contains("<img"), "Must not emit img tag for \(payload)")
                #expect(!html.contains("<script"), "Must not emit script tag for \(payload)")
                #expect(!html.contains("https://evil.example"), "Must not emit external URL for \(payload)")
            }
        }
    }

    #if canImport(AppKit)
    @Test("Real offline WebKit KaTeX renders display & inline formulas with baseline metadata, rejects invalid LaTeX, and enforces trust: false")
    func katexRealWebKitOfflineRenderAndSecurity() async throws {
        guard ProcessInfo.processInfo.environment["CI"] == nil else { return }
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let renderer = HCKaTeXRenderer(
            timeout: .seconds(15),
            cacheDirectory: dir,
            makePage: { try WebKitKaTeXRenderPage() },
            observeMemoryWarnings: false
        )
        defer { renderer.clearAllCaches(clearDisk: true) }

        // Display formulas: fraction, matrix, summation with limits
        let displaySamples = [
            "\\frac{-b \\pm \\sqrt{b^2 - 4ac}}{2a}",
            "\\begin{pmatrix} a_{11} & a_{12} \\\\ a_{21} & a_{22} \\end{pmatrix}",
            "\\sum_{i=1}^{n} \\binom{n}{i} x^i = (1+x)^n",
        ]
        for tex in displaySamples {
            let rendered = try await renderer.render(latex: tex, isDisplay: true, fontSize: 18.5, isDark: false, scale: 2.0)
            #expect(rendered.logicalSize.width > 10, "Expected non-empty width for \(tex)")
            #expect(rendered.logicalSize.height > 10, "Expected non-empty height for \(tex)")
            #expect(HCKaTeXInlineCropper.inkRows(in: rendered.cgImage) != nil, "Expected visible glyph ink for \(tex)")
        }

        // Inline formulas: must carry positive baseline depth for subscripts / fractions / summation
        let inlineSamples = [
            "\\frac{a+b}{c+d}",
            "\\sum_{i=1}^n L_i",
            "\\binom{n}{k} \\cdot \\mathcal{O}(n \\log n)",
        ]
        for tex in inlineSamples {
            let rendered = try await renderer.render(latex: tex, isDisplay: false, fontSize: 17.0, isDark: false, scale: 2.0)
            #expect(rendered.logicalSize.width > 8)
            #expect(rendered.logicalSize.height > 8)
            #expect(rendered.baselineFromBottom > 0, "Expected positive baseline depth for inline \(tex)")
            #expect(HCKaTeXInlineCropper.inkRows(in: rendered.cgImage) != nil, "Expected visible glyph ink for inline \(tex)")
        }

        // Invalid LaTeX produces non-retryable sourceError (so UI falls back cleanly to HCLaTeXMathFormatter)
        do {
            _ = try await renderer.render(latex: "\\frac{1}{", isDisplay: true, fontSize: 18.5, isDark: false, scale: 2.0)
            Issue.record("Expected KaTeX parse error for invalid LaTeX")
        } catch let failure as HCKaTeXRenderer.Failure {
            #expect(failure.kind == .sourceError)
            #expect(!failure.isRetryable)
        }

        // `maxExpand: 500` blocks recursive macro-expansion DoS cleanly with non-retryable sourceError
        do {
            _ = try await renderer.render(latex: "\\def\\a{\\a}\\a", isDisplay: false, fontSize: 17.0, isDark: false, scale: 2.0)
            Issue.record("Expected maxExpand to reject recursive macro DoS")
        } catch let failure as HCKaTeXRenderer.Failure {
            #expect(failure.kind == .sourceError)
            #expect(!failure.isRetryable)
        }

        // `trust: false` neutralizes unsafe HTML/JS macros (`\href{javascript:...}`, `\includegraphics`) without emitting active elements
        let neutralized = try await renderer.render(
            latex: "\\href{javascript:alert(1)}{x}",
            isDisplay: false,
            fontSize: 17.0,
            isDark: false,
            scale: 2.0
        )
        #expect(neutralized.logicalSize.width > 0)
    }
    #endif

    #if canImport(UIKit)
    @Test("HCNativeProse inserts baseline-aligned NSTextAttachment when KaTeX hits, preserves links, VoiceOver text, and height cache invalidation")
    func nativeProseInlineKaTeXAttachmentBaselineLinksAndAccessibility() async throws {
        let dir = Self.makeTempCacheDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let page = MockKaTeXRenderPage()
        let renderer = HCKaTeXRenderer(cacheDirectory: dir, makePage: { page }, observeMemoryWarnings: false)
        let palette = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false)
        let style = HCNativeProseStyle(palette: palette, category: .large)
        let blocks: [MarkdownBlock] = [
            .paragraph(id: 0, text: "已知 [定理](https://example.com/thm) 给出 $\\frac{a+b}{c+d}$ 与 $\\sum_{i=1}^n i$。"),
        ]

        // 1. Before KaTeX cache warms: synchronous fallback text renders immediately with empty mathSignature
        let fallbackSig = HCNativeProseMathSupport.layoutMathSignature(for: blocks, style: style, scale: 2.0, renderer: renderer)
        #expect(fallbackSig.isEmpty)
        let fallbackAttr = HCNativeProseText.build(blocks, style: style, mathRenderer: renderer, displayScale: 2.0)
        #expect(fallbackAttr.string.contains("(a+b) / (c+d)"))

        // 2. Render inline formulas into cache
        let requests = HCNativeProseMathSupport.collectRequests(in: blocks, style: style)
        #expect(requests.count == 2)
        for req in requests {
            _ = try await renderer.render(latex: req.latex, isDisplay: false, fontSize: req.fontSize, isDark: style.isDark, scale: 2.0)
        }

        // 3. Layout signature changes (invalidating fallback height cache) and attachments sit at y = -baselineFromBottom
        let readySig = HCNativeProseMathSupport.layoutMathSignature(for: blocks, style: style, scale: 2.0, renderer: renderer)
        #expect(!readySig.isEmpty)
        #expect(HCNativeProseLayout.key(blocks, style: style, mathSignature: fallbackSig)
                != HCNativeProseLayout.key(blocks, style: style, mathSignature: readySig))

        let richAttr = HCNativeProseText.build(blocks, style: style, mathRenderer: renderer, displayScale: 2.0)
        var attachments: [NSTextAttachment] = []
        richAttr.enumerateAttribute(.attachment, in: NSRange(location: 0, length: richAttr.length)) { value, _, _ in
            if let att = value as? NSTextAttachment {
                attachments.append(att)
            }
        }
        #expect(attachments.count == 2)
        for att in attachments {
            #expect(att.bounds.origin.y == -6.0)
            #expect(att.bounds.width > 0 && att.bounds.height > 0)
        }

        // 4. Link metadata & hit testing remain intact alongside inline KaTeX attachments
        let links = HCNativeLinks.all(in: richAttr)
        #expect(links.count == 1)
        #expect(links.first?.url == URL(string: "https://example.com/thm"))
        #expect(links.first?.title == "定理")

        // 5. VoiceOver spoken text replaces object replacement characters with readable formula text
        let spoken = HCNativeProseMathSupport.accessibleText(for: richAttr)
        #expect(!spoken.contains("\u{FFFC}"))
        #expect(spoken.contains("(a+b) / (c+d)"))
        #expect(spoken.contains("定理"))

        // 6. A link wrapping an inline formula keeps readable VoiceOver title instead of \u{FFFC}
        let linkedFormulaBlocks: [MarkdownBlock] = [
            .paragraph(id: 1, text: "查看 [分式 $\\frac{a+b}{c+d}$](https://example.com/frac)"),
        ]
        let linkedAttr = HCNativeProseText.build(linkedFormulaBlocks, style: style, mathRenderer: renderer, displayScale: 2.0)
        let linkedItems = HCNativeLinks.all(in: linkedAttr)
        #expect(linkedItems.count == 1)
        #expect(linkedItems.first?.title == "分式 (a+b) / (c+d)")
        #expect(linkedItems.first?.title.contains("\u{FFFC}") == false)
    }
    #endif
}
