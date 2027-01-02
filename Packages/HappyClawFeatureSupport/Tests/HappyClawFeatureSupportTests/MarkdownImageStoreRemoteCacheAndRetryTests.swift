import CoreGraphics
import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import ImageIO
import Testing
@testable import HappyClawFeatureSupport

@Suite("FLP-526 MarkdownImageStore Remote Disk LRU & 3-Step Retry")
struct MarkdownImageStoreRemoteCacheAndRetryTests {
    private static func makeValidPNG() throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        let ctx = try #require(CGContext(
            data: nil,
            width: 2,
            height: 2,
            bitsPerComponent: 8,
            bytesPerRow: 8,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ))
        ctx.setFillColor(red: 0.2, green: 0.6, blue: 0.9, alpha: 1.0)
        ctx.fill(CGRect(x: 0, y: 0, width: 2, height: 2))
        let image = try #require(ctx.makeImage())
        let out = NSMutableData()
        let dest = try #require(CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        return out as Data
    }
    private final class RecordingClock: Clock, @unchecked Sendable {
        struct Instant: InstantProtocol {
            var offset: Duration
            func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
            func duration(to other: Instant) -> Duration { other.offset - offset }
            static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
        }
        private let lock = NSLock()
        private var recordedDelays: [Duration] = []
        var delays: [Duration] { lock.withLock { recordedDelays } }
        var now: Instant { Instant(offset: .zero) }
        var minimumResolution: Duration { .zero }

        func sleep(until deadline: Instant, tolerance: Duration?) async throws {
            try Task.checkCancellation()
            lock.withLock { recordedDelays.append(deadline.offset) }
        }
    }

    private final class CounterBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func increment() -> Int {
            lock.withLock {
                value += 1
                return value
            }
        }
        var current: Int { lock.withLock { value } }
    }

    @Test("Approved remote image persists in account disk LRU and survives memory warning / relaunch without re-prompting consent")
    @MainActor
    func approvedRemoteImageSurvivesMemoryWarningAndRelaunchWithoutConsentPrompt() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-md-remote-disk-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let url = try #require(URL(string: "https://cdn.example.com/hero.png"))
        let payload = try Self.makeValidPNG()
        let networkCalls = CounterBox()
        let diskA = HCRemoteImageDiskCache(accountHash: "user-alpha", baseDirectory: root)
        let scope = AccountTaskScope()

        let store = MarkdownImageStore(
            remoteFetcher: { _ in
                _ = networkCalls.increment()
                return payload
            },
            remoteDiskCache: diskA,
            remoteRetryDelays: [.milliseconds(10), .milliseconds(20), .milliseconds(40)],
            retryClock: RecordingClock()
        )

        // Before approval, firstFrame asks consent.
        if case .askConsent = store.firstFrame(.remote(url), slot: "s1|\(url.absoluteString)", remoteApproved: false) {
            // expected
        } else {
            Issue.record("Expected askConsent before initial approval")
        }

        // User approves and loads -> fetched once and persisted to disk.
        let loaded = await store.load(.remote(url), workspace: nil, scope: scope)
        #expect(loaded == payload)
        #expect(networkCalls.current == 1)

        // Memory warning wipes RAM caches, yet firstFrame does NOT re-prompt consent and load hits disk with 0 network calls.
        store.clearMemoryCaches()
        if case .loading = store.firstFrame(.remote(url), slot: "s1|\(url.absoluteString)", remoteApproved: false) {
            // expected
        } else {
            Issue.record("Expected .loading after memory warning when disk cache holds approved image")
        }
        let reloaded = await store.load(.remote(url), workspace: nil, scope: scope)
        #expect(reloaded == payload)
        #expect(networkCalls.current == 1)

        // Relaunch (brand new MarkdownImageStore on same account disk directory):
        // 1) Before warming index, containsInMemoryIndex is non-blocking (false), yet loadCachedRemoteImageOnly
        //    still recovers the disk entry off-main with ZERO network calls.
        let relaunchedCalls = CounterBox()
        let relaunchedDisk = HCRemoteImageDiskCache(accountHash: "user-alpha", baseDirectory: root)
        let relaunchedStore = MarkdownImageStore(
            remoteFetcher: { _ in
                _ = relaunchedCalls.increment()
                return nil
            },
            remoteDiskCache: relaunchedDisk,
            retryClock: RecordingClock()
        )
        #expect(relaunchedStore.hasUnwarmedRemoteDiskCache)
        #expect(await relaunchedStore.loadCachedRemoteImageOnly(url) == payload)
        #expect(relaunchedCalls.current == 0)
        #expect(!relaunchedStore.hasUnwarmedRemoteDiskCache)

        // 2) After warming index (and even after another memory warning), firstFrame synchronously
        //    returns .loading without re-prompting consent.
        relaunchedStore.clearMemoryCaches()
        if case .loading = relaunchedStore.firstFrame(.remote(url), slot: "s1|\(url.absoluteString)", remoteApproved: false) {
            // expected
        } else {
            Issue.record("Expected .loading after relaunch from warmed account disk cache")
        }
        #expect(await relaunchedStore.load(.remote(url), workspace: nil, scope: scope) == payload)
        #expect(relaunchedCalls.current == 0)

        // 3) If an unapproved URL is missing from disk (or evicted externally), loadCachedRemoteImageOnly
        //    returns nil with ZERO network calls so unconsented loads never silently contact the host.
        let vanishedURL = try #require(URL(string: "https://cdn.example.com/vanished.png"))
        #expect(await relaunchedStore.loadCachedRemoteImageOnly(vanishedURL) == nil)
        #expect(relaunchedCalls.current == 0)

        // 4) Non-decodable bytes (e.g. HTML error page or corrupt payload) must NEVER be persisted to
        //    the account disk cache, avoiding permanent cache poisoning.
        let corruptURL = try #require(URL(string: "https://cdn.example.com/corrupt.png"))
        let corruptBytes = Data("<html><body>502 Bad Gateway</body></html>".utf8)
        #expect(!MarkdownImageStore.isDecodableImageData(corruptBytes))
        let corruptDisk = HCRemoteImageDiskCache(accountHash: "user-corrupt-check", baseDirectory: root)
        let corruptStore = MarkdownImageStore(
            remoteFetcher: { _ in corruptBytes },
            remoteDiskCache: corruptDisk,
            retryClock: RecordingClock()
        )
        let corruptResult = await corruptStore.loadWithPolicy(.remote(corruptURL), workspace: nil, scope: scope)
        #expect(corruptResult?.cacheable == false)
        #expect(!corruptDisk.contains(url: corruptURL))
        #expect(await corruptStore.loadCachedRemoteImageOnly(corruptURL) == nil)

        // Another account (user-beta) cannot see user-alpha's cached remote image.
        let storeBeta = MarkdownImageStore(
            remoteDiskCache: HCRemoteImageDiskCache(accountHash: "user-beta", baseDirectory: root)
        )
        if case .askConsent = storeBeta.firstFrame(.remote(url), slot: "s1|\(url.absoluteString)", remoteApproved: false) {
            // expected
        } else {
            Issue.record("Expected account isolation: user-beta must still ask consent")
        }

        // Sign-out / account-switch clear wipes disk cache so consent is required again.
        relaunchedStore.resetAll(clearDisk: true)
        if case .askConsent = relaunchedStore.firstFrame(.remote(url), slot: "s1|\(url.absoluteString)", remoteApproved: false) {
            // expected
        } else {
            Issue.record("Expected askConsent after resetAll(clearDisk: true)")
        }
    }

    @Test("Transient remote image failures retry up to 3 exponential-backoff steps; permanent failures do not retry")
    @MainActor
    func remoteImageThreeStepExponentialBackoffRetryAndPermanentStop() async throws {
        let url = try #require(URL(string: "https://cdn.example.com/flaky.png"))
        let payload = Data(repeating: 0x5A, count: 128)
        let clock = RecordingClock()
        let attempts = CounterBox()
        let scope = AccountTaskScope()

        let store = MarkdownImageStore(
            remoteFetcher: { _ in
                let n = attempts.increment()
                return n == 4 ? payload : nil
            },
            remoteRetryDelays: MarkdownImageStore.defaultRemoteRetryDelays,
            retryClock: clock
        )

        // Fails 3 times, succeeds on 4th attempt (3 retry steps with exponential delays).
        let result = await store.load(.remote(url), workspace: nil, scope: scope)
        #expect(result == payload)
        #expect(attempts.current == 4)
        #expect(clock.delays == MarkdownImageStore.defaultRemoteRetryDelays)
        #expect(clock.delays.count == 3)

        // Permanent failure (e.g. 404 / invalid MIME / disallowed redirect) aborts immediately with 0 retries.
        let permClock = RecordingClock()
        let permAttempts = CounterBox()
        let permStore = MarkdownImageStore(
            remoteRetryDelays: MarkdownImageStore.defaultRemoteRetryDelays,
            retryClock: permClock,
            remoteOutcomeFetcher: { _ in
                _ = permAttempts.increment()
                return .permanentFailure
            }
        )
        let permURL = try #require(URL(string: "https://cdn.example.com/not-found.png"))
        #expect(await permStore.load(.remote(permURL), workspace: nil, scope: scope) == nil)
        #expect(permAttempts.current == 1)
        #expect(permClock.delays.isEmpty)

        // HTTP status retry classification: 429/503 retryable, 404 permanent.
        let resp429 = try #require(HTTPURLResponse(url: permURL, statusCode: 429, httpVersion: nil, headerFields: nil))
        let resp503 = try #require(HTTPURLResponse(url: permURL, statusCode: 503, httpVersion: nil, headerFields: nil))
        let resp404 = try #require(HTTPURLResponse(url: permURL, statusCode: 404, httpVersion: nil, headerFields: nil))
        #expect(MarkdownImageStore.isRetryableRejectedResponse(resp429))
        #expect(MarkdownImageStore.isRetryableRejectedResponse(resp503))
        #expect(!MarkdownImageStore.isRetryableRejectedResponse(resp404))

        // Real RemoteFetch URLSession delegate error classification: TLS cert errors are permanent;
        // network timeouts / lost connections are transient and retryable.
        let dummySession = URLSession(configuration: .ephemeral)
        defer { dummySession.invalidateAndCancel() }
        let dummyTask = dummySession.dataTask(with: permURL)

        let tlsFetch = MarkdownImageStore.RemoteFetch()
        tlsFetch.urlSession(dummySession, task: dummyTask, didCompleteWithError: URLError(.serverCertificateUntrusted))
        #expect(!tlsFetch.isRetryableFailure)

        let timeoutFetch = MarkdownImageStore.RemoteFetch()
        timeoutFetch.urlSession(dummySession, task: dummyTask, didCompleteWithError: URLError(.timedOut))
        #expect(timeoutFetch.isRetryableFailure)

        // Same delegate receiving HTTP 503 (cancelling the task) followed by URLError(.cancelled)
        // must freeze retryableFailure == true on first completion and NOT overwrite it with false.
        let retryThenCancelFetch = MarkdownImageStore.RemoteFetch()
        var disposition: URLSession.ResponseDisposition?
        retryThenCancelFetch.urlSession(dummySession, dataTask: dummyTask, didReceive: resp503) {
            disposition = $0
        }
        #expect(disposition == .cancel)
        retryThenCancelFetch.urlSession(dummySession, task: dummyTask, didCompleteWithError: URLError(.cancelled))
        #expect(retryThenCancelFetch.isRetryableFailure)

        // Conversely, HTTP 404 followed by URLError(.cancelled) stays permanently non-retryable.
        let permanentThenCancelFetch = MarkdownImageStore.RemoteFetch()
        permanentThenCancelFetch.urlSession(dummySession, dataTask: dummyTask, didReceive: resp404) { _ in }
        permanentThenCancelFetch.urlSession(dummySession, task: dummyTask, didCompleteWithError: URLError(.cancelled))
        #expect(!permanentThenCancelFetch.isRetryableFailure)
    }
}
