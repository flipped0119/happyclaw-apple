#if DEBUG
import CoreGraphics
import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

@Suite("KaTeX cache teardown on sign-out and account user-id reset")
@MainActor
struct KaTeXTeardownRegressionTests {

    private static func makeTempDir(prefix: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
    }

    private static func makeTestFormula(
        width: Int = 120,
        height: Int = 48,
        scale: CGFloat = 2.0,
        baselineFromBottom: CGFloat = 6.0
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
            preservesOriginalColors: false
        )
    }

    @MainActor
    private final class MockKaTeXRenderPage: HCKaTeXRenderPage {
        var onTermination: (@MainActor () -> Void)?
        var discardCalls = 0

        func load(_ complete: @escaping @MainActor (Result<Void, HCKaTeXRenderer.Failure>) -> Void) {
            complete(.success(()))
        }

        func render(
            latex: String,
            isDisplay: Bool,
            fontSize: CGFloat,
            isDark: Bool,
            maxWidth: CGFloat,
            completion: @escaping @MainActor (Result<HCKaTeXDrawingMetrics, HCKaTeXRenderer.Failure>) -> Void
        ) {
            if latex == "\\invalid{" {
                completion(.failure(.sourceError("KaTeX parse error")))
                return
            }
            let line: HCKaTeXDrawingMetrics.Line? = isDisplay ? nil : .init(baseline: 80, top: 68, bottom: 84)
            completion(.success(HCKaTeXDrawingMetrics(rect: CGRect(x: 64, y: 64, width: 60, height: 24), line: line)))
        }

        func snapshot(
            metrics: HCKaTeXDrawingMetrics,
            isDisplay: Bool,
            targetScale: CGFloat,
            preservesOriginalColors: Bool,
            completion: @escaping @MainActor (Result<HCKaTeXRenderedFormula, HCKaTeXRenderer.Failure>) -> Void
        ) {
            if let formula = try? KaTeXTeardownRegressionTests.makeTestFormula(
                scale: targetScale,
                baselineFromBottom: isDisplay ? 0 : 6.0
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

    private func makeStore(
        defaults: UserDefaults,
        stateCacheDir: URL,
        outboxDir: URL,
        persistent: Bool
    ) -> AppStore {
        AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: StubHTTPTransport(),
            stateCacheDirectory: stateCacheDir,
            outboxDirectory: outboxDir,
            autoRestore: false,
            enableWebSocket: false,
            enableMessageDiskCache: false,
            persistsSessionState: persistent
        )
    }

    @Test("Sign-out clears KaTeX memory, failure cache, WebKit page, and on-disk PNGs unrecoverably while ephemeral teardown preserves disk")
    func signOutClearsKaTeXMemoryFailurePageAndDiskCachesUnrecoverably() async throws {
        let suite = "hc-katex-signout-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let katexDir = Self.makeTempDir(prefix: "hc-katex-signout-cache")
        let stateCacheDir = Self.makeTempDir(prefix: "hc-katex-signout-state")
        let outboxDir = Self.makeTempDir(prefix: "hc-katex-signout-outbox")
        defer {
            try? FileManager.default.removeItem(at: katexDir)
            try? FileManager.default.removeItem(at: stateCacheDir)
            try? FileManager.default.removeItem(at: outboxDir)
        }

        let privateFormula = "\\text{private-salary-42} + \\frac{a}{b}"
        let invalidFormula = "\\invalid{"
        let page = MockKaTeXRenderPage()
        let renderer = HCKaTeXRenderer(
            cacheDirectory: katexDir,
            makePage: { page },
            observeMemoryWarnings: false
        )

        _ = try await renderer.render(latex: privateFormula, isDisplay: false, fontSize: 17, isDark: false, scale: 2)
        do {
            _ = try await renderer.render(latex: invalidFormula, isDisplay: true, fontSize: 18, isDark: false, scale: 2)
            Issue.record("Expected sourceError to populate failureCache")
        } catch let failure as HCKaTeXRenderer.Failure {
            #expect(failure.kind == .sourceError)
        }
        await renderer.waitForPendingDiskWrites()

        let key = HCKaTeXRenderer.cacheKey(latex: privateFormula, isDisplay: false, fontSize: 17, isDark: false, scale: 2)
        let pngURL = katexDir.appendingPathComponent("\(key).png", isDirectory: false)
        #expect(renderer.cachedFormula(latex: privateFormula, isDisplay: false, fontSize: 17, isDark: false, scale: 2) != nil)
        #expect(renderer.cachedFailure(latex: invalidFormula, isDisplay: true, fontSize: 18, isDark: false, scale: 2) != nil)
        #expect(FileManager.default.fileExists(atPath: pngURL.path))
        #expect(page.discardCalls == 0)

        // Ephemeral session close clears memory, failure cache, and WebKit page without wiping persistent disk cache.
        let ephemeralStore = makeStore(
            defaults: defaults,
            stateCacheDir: stateCacheDir,
            outboxDir: outboxDir,
            persistent: false
        )
        HCKaTeXRenderer.withSharedForTests(renderer) {
            _ = ephemeralStore.prepareForSessionClose(reason: .signOut())
        }
        await renderer.waitForPendingDiskWrites()
        #expect(renderer.cachedFormula(latex: privateFormula, isDisplay: false, fontSize: 17, isDark: false, scale: 2) == nil)
        #expect(renderer.cachedFailure(latex: invalidFormula, isDisplay: true, fontSize: 18, isDark: false, scale: 2) == nil)
        #expect(page.discardCalls == 1)
        #expect(FileManager.default.fileExists(atPath: pngURL.path))

        // Re-populate memory, failure cache, and active WebKit page, then perform persistent sign-out.
        _ = try await renderer.render(latex: privateFormula, isDisplay: false, fontSize: 17, isDark: false, scale: 2)
        do {
            _ = try await renderer.render(latex: invalidFormula, isDisplay: true, fontSize: 18, isDark: false, scale: 2)
            Issue.record("Expected sourceError")
        } catch let failure as HCKaTeXRenderer.Failure {
            #expect(failure.kind == .sourceError)
        }
        #expect(renderer.cachedFormula(latex: privateFormula, isDisplay: false, fontSize: 17, isDark: false, scale: 2) != nil)
        #expect(renderer.cachedFailure(latex: invalidFormula, isDisplay: true, fontSize: 18, isDark: false, scale: 2) != nil)

        let persistentStore = makeStore(
            defaults: defaults,
            stateCacheDir: stateCacheDir,
            outboxDir: outboxDir,
            persistent: true
        )
        HCKaTeXRenderer.withSharedForTests(renderer) {
            _ = persistentStore.prepareForSessionClose(reason: .signOut())
        }
        #expect(renderer.cachedFormula(latex: privateFormula, isDisplay: false, fontSize: 17, isDark: false, scale: 2) == nil)
        #expect(renderer.cachedFailure(latex: invalidFormula, isDisplay: true, fontSize: 18, isDark: false, scale: 2) == nil)
        #expect(page.discardCalls == 2)

        await renderer.waitForPendingDiskWrites()
        #expect(!FileManager.default.fileExists(atPath: pngURL.path))
        #expect(!FileManager.default.fileExists(atPath: katexDir.path))

        // Confirm the signed-out account's formula cannot be recovered from disk after teardown.
        let diskOnlyRenderer = HCKaTeXRenderer(
            cacheDirectory: katexDir,
            makePage: { throw HCKaTeXRenderer.Failure.unavailable },
            observeMemoryWarnings: false
        )
        do {
            _ = try await diskOnlyRenderer.render(latex: privateFormula, isDisplay: false, fontSize: 17, isDark: false, scale: 2)
            Issue.record("Signed-out KaTeX formula must not be recoverable from disk cache")
        } catch let failure as HCKaTeXRenderer.Failure {
            #expect(failure == .unavailable)
        }
    }

    @Test("Account user-id recreation reset clears KaTeX memory, failure cache, WebKit page, and on-disk PNGs")
    func userIdChangeResetClearsKaTeXMemoryFailurePageAndDiskCaches() async throws {
        let suite = "hc-katex-userid-reset-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let katexDir = Self.makeTempDir(prefix: "hc-katex-reset-cache")
        let stateCacheDir = Self.makeTempDir(prefix: "hc-katex-reset-state")
        let outboxDir = Self.makeTempDir(prefix: "hc-katex-reset-outbox")
        defer {
            try? FileManager.default.removeItem(at: katexDir)
            try? FileManager.default.removeItem(at: stateCacheDir)
            try? FileManager.default.removeItem(at: outboxDir)
        }

        let privateFormula = "\\text{old-user-id-secret} + \\sum_{i=1}^n x_i"
        let invalidFormula = "\\invalid{"
        let page = MockKaTeXRenderPage()
        let renderer = HCKaTeXRenderer(
            cacheDirectory: katexDir,
            makePage: { page },
            observeMemoryWarnings: false
        )

        _ = try await renderer.render(latex: privateFormula, isDisplay: true, fontSize: 18, isDark: true, scale: 2)
        do {
            _ = try await renderer.render(latex: invalidFormula, isDisplay: true, fontSize: 18, isDark: true, scale: 2)
            Issue.record("Expected sourceError")
        } catch let failure as HCKaTeXRenderer.Failure {
            #expect(failure.kind == .sourceError)
        }
        await renderer.waitForPendingDiskWrites()

        let key = HCKaTeXRenderer.cacheKey(latex: privateFormula, isDisplay: true, fontSize: 18, isDark: true, scale: 2)
        let pngURL = katexDir.appendingPathComponent("\(key).png", isDirectory: false)
        #expect(renderer.cachedFormula(latex: privateFormula, isDisplay: true, fontSize: 18, isDark: true, scale: 2) != nil)
        #expect(renderer.cachedFailure(latex: invalidFormula, isDisplay: true, fontSize: 18, isDark: true, scale: 2) != nil)
        #expect(FileManager.default.fileExists(atPath: pngURL.path))
        #expect(page.discardCalls == 0)

        let persistentStore = makeStore(
            defaults: defaults,
            stateCacheDir: stateCacheDir,
            outboxDir: outboxDir,
            persistent: true
        )
        HCKaTeXRenderer.withSharedForTests(renderer) {
            persistentStore.resetAccountCachesAndLocalStoreForUserIdChange(
                previousUserId: "user-old",
                newUserId: "user-new",
                priorCheck: nil
            )
        }
        #expect(renderer.cachedFormula(latex: privateFormula, isDisplay: true, fontSize: 18, isDark: true, scale: 2) == nil)
        #expect(renderer.cachedFailure(latex: invalidFormula, isDisplay: true, fontSize: 18, isDark: true, scale: 2) == nil)
        #expect(page.discardCalls == 1)

        await renderer.waitForPendingDiskWrites()
        #expect(!FileManager.default.fileExists(atPath: pngURL.path))
        #expect(!FileManager.default.fileExists(atPath: katexDir.path))

        // Confirm the old user's formula cannot be recovered from disk after user-id reset.
        let diskOnlyRenderer = HCKaTeXRenderer(
            cacheDirectory: katexDir,
            makePage: { throw HCKaTeXRenderer.Failure.unavailable },
            observeMemoryWarnings: false
        )
        do {
            _ = try await diskOnlyRenderer.render(latex: privateFormula, isDisplay: true, fontSize: 18, isDark: true, scale: 2)
            Issue.record("Old user's KaTeX formula must not be recoverable from disk after user-id reset")
        } catch let failure as HCKaTeXRenderer.Failure {
            #expect(failure == .unavailable)
        }
    }
}
#endif
