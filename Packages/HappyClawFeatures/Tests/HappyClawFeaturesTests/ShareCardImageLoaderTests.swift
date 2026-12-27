import CoreGraphics
import HappyClawChatUI
import Foundation
import ImageIO
import Testing
import HappyClawCore
import HappyClawKit
import HappyClawSession
@testable import HappyClawFeatures
import HappyClawFeatureSupport

/// Image preloading for the share card: deadline, cancellation and every unavailable branch.
@MainActor
struct ShareCardImageLoaderTests {
    /// Suspends until the calling task is cancelled (no wall-clock sleep).
    private static func waitForCancellation() async {
        let (stream, continuation) = AsyncStream<Never>.makeStream()
        await withTaskCancellationHandler {
            for await _ in stream {}
        } onCancel: {
            continuation.finish()
        }
    }

    private func bitmap() throws -> CGImage {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        return try #require(context.makeImage())
    }

    private func pngData() throws -> Data {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try bitmap(), nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func reason(_ image: HCShareCardImage?) -> String? {
        if case .unavailable(let reason) = image { return reason }
        return nil
    }

    private func isBitmap(_ image: HCShareCardImage?) -> Bool {
        if case .bitmap = image { return true }
        return false
    }

    private func makeAppStore() -> AppStore {
        let suite = "share-card-images-\(UUID())"
        let defaults = TestDefaults.suite(named: suite)!
        defaults.removePersistentDomain(forName: suite)
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let transport = StubHTTPTransport()
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults,
                             cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
                             stateCacheDirectory: tmp.appendingPathComponent("state"),
                             outboxDirectory: tmp.appendingPathComponent("outbox"),
                             autoRestore: false, enableWebSocket: false, enableMessageDiskCache: false,
                             persistsSessionState: false)
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig",
                                             transport: transport)
        return store
    }

    private let requests: [(id: Int, source: MarkdownImageSource)] = [
        (1, .workspace("slow.png")), (2, .workspace("fast.png")),
    ]

    // MARK: Deadline and cancellation

    @Test func slowImageTimesOutWhileFastOneLoads() async throws {
        let image = try bitmap()
        let result = await HCShareCardImageLoader.load(requests, timeout: .milliseconds(50)) { source in
            if case .workspace("slow.png") = source {
                await Self.waitForCancellation()
                return .unavailable(HCShareCardImageLoader.failedReason)
            }
            return .bitmap(image)
        }
        #expect(reason(result[1]) == HCShareCardImageLoader.timedOutReason)
        #expect(isBitmap(result[2]))
    }

    @Test func cancellingTheCallerStopsEveryLoad() async {
        let started = AsyncStream<Void>.makeStream()
        let task = Task { @MainActor in
            await HCShareCardImageLoader.load(requests, timeout: .seconds(600)) { _ in
                started.continuation.yield()
                await Self.waitForCancellation()
                return .unavailable(HCShareCardImageLoader.failedReason)
            }
        }
        var iterator = started.stream.makeAsyncIterator()
        _ = await iterator.next()
        task.cancel()
        // Returns at once instead of waiting out the 10-minute deadline.
        let result = await task.value
        #expect(result.count == 2)
        #expect(result.values.allSatisfy { reason($0) == HCShareCardImageLoader.timedOutReason })
    }

    @Test func cancelledLoadIsNotKept() async {
        let cancelled = Task { @MainActor in
            await HCShareCardImageLoader.loadUnlessCancelled {
                withUnsafeCurrentTask { $0?.cancel() }
                return [1: .unavailable(HCShareCardImageLoader.timedOutReason)]
            }
        }
        #expect(await cancelled.value == nil)
        let kept = await HCShareCardImageLoader.loadUnlessCancelled { [1: .unavailable("x")] }
        #expect(reason(kept?[1]) == "x")
    }

    // MARK: Unavailable branches

    @Test func withoutAnAccountEveryImageIsUnavailable() async {
        let store = makeAppStore()
        let blocks = MarkdownReader.parse("![a](a.png)\n\n文字\n\n![b](https://example.com/b.png)")
        let result = await HCShareCardImageLoader.load(blocks: blocks, sessionKey: "web:w#agent:s", store: store)
        #expect(result.count == 2)
        #expect(result.values.allSatisfy { reason($0) == HCShareCardImageLoader.failedReason })
        #expect(await HCShareCardImageLoader.load(blocks: MarkdownReader.parse("无图"), sessionKey: nil, store: store).isEmpty)
    }

    @Test func singleImageReportsWhyItIsNotDrawn() async throws {
        let store = makeAppStore()
        let png = try pngData()
        let images = MarkdownImageStore(remoteFetcher: { _ in nil }, workspaceFetcher: { _, path in
            switch path {
            case "ok.png": png
            case "garbage.png": Data([1, 2, 3, 4])
            default: nil
            }
        })
        func load(_ source: MarkdownImageSource) async -> HCShareCardImage {
            await HCShareCardImageLoader.load(source, sessionKey: "web:w1#agent:s1", images: images, store: store)
        }
        // A remote image the reader never loaded is not fetched for the card.
        #expect(reason(await load(.remote(URL(string: "https://example.com/r.png")!)))?.contains("example.com") == true)
        #expect(reason(await load(.workspace("notes.txt"))) == "不是图片文件")
        #expect(reason(await load(.workspace("missing.png"))) == HCShareCardImageLoader.failedReason)
        #expect(reason(await load(.workspace("garbage.png"))) == "图片格式不受支持")
        #expect(isBitmap(await load(.workspace("ok.png"))))
    }
}
