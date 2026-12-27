import Foundation
import HappyClawChatUI
import Testing
import HappyClawCore
import HappyClawKit
import HappyClawSession
@testable import HappyClawFeatures
import HappyClawFeatureSupport

/// Holds a fake fetch until released; counts calls.
private actor HeldFetch {
    private(set) var calls = 0
    private var held: [CheckedContinuation<Void, Never>] = []
    private var isOpen = false
    func fetch(_ bytes: Data) async -> Data? {
        calls += 1
        if !isOpen { await withCheckedContinuation { held.append($0) } }
        return bytes
    }
    func open() { isOpen = true; held.forEach { $0.resume() }; held = [] }
}

private actor Counter {
    private(set) var value = 0
    func bump() { value += 1 }
}

@MainActor
private final class Clock { var now = Date(timeIntervalSince1970: 1_000_000) }

@MainActor
private final class Toasts { var messages: [String] = []; var produced = 0; var saved = 0 }

@MainActor
struct MarkdownImageFollowupTests {
    private let url = URL(string: "https://example.com/a.png")!

    private func workspace(_ jid: String = "web:w1", session: String? = "s1") -> MarkdownImageStore.WorkspaceContext {
        let client = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig",
                                        transport: StubHTTPTransport())
        return .init(client: client, workspaceJid: jid, sessionId: session)
    }

    // MARK: Shared download

    #if DEBUG

    @Test func cancelledRowLeavesTheSharedDownloadAtOnce() async {
        let fetch = HeldFetch()
        let store = MarkdownImageStore(remoteFetcher: { _ in await fetch.fetch(Data([7])) })
        let scope = AccountTaskScope()
        let leaving = Task { await store.load(.remote(url), workspace: nil, scope: scope) }
        let staying = Task { await store.load(.remote(url), workspace: nil, scope: scope) }
        for _ in 0..<1_000 where store.waiterCount(forRemote: url) < 2 { await Task.yield() }
        #expect(store.waiterCount(forRemote: url) == 2)
        leaving.cancel()
        // Answered with nil while the download is still held, and taken off the request.
        #expect(await leaving.value == nil)
        for _ in 0..<1_000 where store.waiterCount(forRemote: url) > 1 { await Task.yield() }
        #expect(store.waiterCount(forRemote: url) == 1)
        await fetch.open()
        #expect(await staying.value == Data([7]))
        #expect(await fetch.calls == 1)
    }
    #endif

    // MARK: Workspace TTL

    @Test func workspaceBytesAreReusedWithinTTLAndRefetchedAfter() async {
        let fetch = HeldFetch()
        await fetch.open()
        let clock = Clock()
        let store = MarkdownImageStore(workspaceFetcher: { _, _ in await fetch.fetch(Data([1])) },
                                       now: { clock.now })
        let ws = workspace()
        let scope = AccountTaskScope()
        #expect(await store.load(.workspace("a.png"), workspace: ws, scope: scope) == Data([1]))
        clock.now += MarkdownImageStore.workspaceTTL - 1
        #expect(await store.load(.workspace("a.png"), workspace: ws, scope: scope) == Data([1]))
        #expect(await fetch.calls == 1)
        clock.now += 2
        #expect(await store.load(.workspace("a.png"), workspace: ws, scope: scope) == Data([1]))
        #expect(await fetch.calls == 2)
    }

    @Test func workspaceCacheIsPerSession() async {
        let fetch = HeldFetch()
        await fetch.open()
        let store = MarkdownImageStore(workspaceFetcher: { _, _ in await fetch.fetch(Data([1])) })
        let scope = AccountTaskScope()
        _ = await store.load(.workspace("a.png"), workspace: workspace(session: "s1"), scope: scope)
        _ = await store.load(.workspace("a.png"), workspace: workspace(session: "s2"), scope: scope)
        #expect(await fetch.calls == 2)
    }

    @Test func boundedWorkspaceFetchChecksSizeBeforeAndAfterDownload() async {
        let downloads = Counter()
        let tooBig = await MarkdownImageStore.boundedWorkspaceFetch(
            size: { Int64(MarkdownImageStore.byteLimit) + 1 }, download: { await downloads.bump(); return Data([1]) })
        #expect(tooBig == nil)
        #expect(await downloads.value == 0)
        let unknownSize = await MarkdownImageStore.boundedWorkspaceFetch(size: { nil }, download: { Data([2]) })
        #expect(unknownSize == Data([2]))
        let lied = await MarkdownImageStore.boundedWorkspaceFetch(
            size: { 1 }, download: { Data(count: MarkdownImageStore.byteLimit + 1) })
        #expect(lied == nil)
    }

    // MARK: workspaceContext

    private func makeAppStore() -> AppStore {
        let suite = "mdimg-\(UUID())"
        let defaults = TestDefaults.suite(named: suite)!
        defaults.removePersistentDomain(forName: suite)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mdimg-\(UUID())", isDirectory: true)
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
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

    @Test func workspaceContextUsesTheMessageSession() {
        let store = makeAppStore()
        store.selectedWorkspaceJid = "web:active"
        store.selectedSessionId = "active-s"
        let ctx = MarkdownImageStore.workspaceContext(of: store, sessionKey: "web:w1#agent:s9")
        #expect(ctx?.workspaceJid == "web:w1")
        #expect(ctx?.sessionId == "s9")
    }

    @Test func workspaceContextFallsBackToTheActiveSession() {
        let store = makeAppStore()
        store.selectedWorkspaceJid = "web:active"
        store.selectedSessionId = "active-s"
        for key in [nil, ""] as [String?] {
            let ctx = MarkdownImageStore.workspaceContext(of: store, sessionKey: key)
            #expect(ctx?.workspaceJid == "web:active")
            #expect(ctx?.sessionId == "active-s")
        }
    }

    @Test func workspaceContextNeedsAClient() {
        let store = makeAppStore()
        store.selectedWorkspaceJid = "web:active"
        store.apiClient = nil
        #expect(MarkdownImageStore.workspaceContext(of: store, sessionKey: "web:w1#agent:s1") == nil)
    }

    // MARK: Consent gate

    @Test func remoteImagesAskForConsentUntilApprovedOrCached() {
        let source = MarkdownImageSource.remote(url)
        #expect(MarkdownImageStore.loadGate(source, remoteApproved: false, hasDecoded: false, hasCachedBytes: false)
                == .askConsent(host: "example.com"))
        #expect(MarkdownImageStore.loadGate(source, remoteApproved: true, hasDecoded: false, hasCachedBytes: false) == .proceed)
        #expect(MarkdownImageStore.loadGate(source, remoteApproved: false, hasDecoded: true, hasCachedBytes: false) == .proceed)
        #expect(MarkdownImageStore.loadGate(source, remoteApproved: false, hasDecoded: false, hasCachedBytes: true) == .proceed)
        // Restored from cache without a fresh tap: never refresh from the host on our own.
        #expect(!MarkdownImageStore.refreshesAfterRestore(source, remoteApproved: false))
        #expect(MarkdownImageStore.refreshesAfterRestore(source, remoteApproved: true))
        #expect(MarkdownImageStore.refreshesAfterRestore(.workspace("a.png"), remoteApproved: false))
    }

    @Test func unsafeOrNonImageSourcesAreRefusedWithoutAsking() {
        if case .unsupported = MarkdownImageStore.loadGate(.remote(URL(string: "http://example.com/a.png")!),
                                                          remoteApproved: false, hasDecoded: false, hasCachedBytes: false) {
        } else { Issue.record("plain http should be refused") }
        if case .unsupported = MarkdownImageStore.loadGate(.workspace("notes.txt"), remoteApproved: true,
                                                          hasDecoded: false, hasCachedBytes: false) {
        } else { Issue.record("non-image workspace path should be refused") }
        #expect(MarkdownImageStore.loadGate(.workspace("a.png"), remoteApproved: false, hasDecoded: false, hasCachedBytes: false) == .proceed)
    }

    // MARK: RemoteFetch delegate

    #if DEBUG

    private func response(_ status: Int, type: String, at target: URL? = nil) -> HTTPURLResponse {
        HTTPURLResponse(url: target ?? url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": type])!
    }

    @Test func remoteFetchRefusesNonImageAndErrorResponses() {
        for bad in [response(200, type: "text/html"), response(404, type: "image/png")] {
            let fetch = MarkdownImageStore.RemoteFetch()
            let task = URLSession.shared.dataTask(with: url)
            var disposition: URLSession.ResponseDisposition?
            fetch.urlSession(URLSession.shared, dataTask: task, didReceive: bad) { disposition = $0 }
            #expect(disposition == .cancel)
            #expect(fetch.outcome == .some(nil))
        }
    }

    @Test func remoteFetchAcceptsAnImageAndReturnsItsBytes() {
        let fetch = MarkdownImageStore.RemoteFetch()
        let task = URLSession.shared.dataTask(with: url)
        var disposition: URLSession.ResponseDisposition?
        fetch.urlSession(URLSession.shared, dataTask: task, didReceive: response(200, type: "image/png")) { disposition = $0 }
        #expect(disposition == .allow)
        fetch.urlSession(URLSession.shared, dataTask: task, didReceive: Data([1, 2]))
        fetch.urlSession(URLSession.shared, task: task, didCompleteWithError: nil)
        #expect(fetch.outcome == .some(Data([1, 2])))
    }

    @Test func remoteFetchStopsAtTheByteLimit() {
        let fetch = MarkdownImageStore.RemoteFetch()
        let task = URLSession.shared.dataTask(with: url)
        fetch.urlSession(URLSession.shared, dataTask: task, didReceive: Data(count: MarkdownImageStore.byteLimit))
        #expect(fetch.outcome == nil)
        fetch.urlSession(URLSession.shared, dataTask: task, didReceive: Data([0]))
        #expect(fetch.outcome == .some(nil))
        // Bytes after the refusal do not revive it.
        fetch.urlSession(URLSession.shared, task: task, didCompleteWithError: nil)
        #expect(fetch.outcome == .some(nil))
    }

    @Test func remoteFetchRefusesRedirectsThatLeaveHTTPS() {
        let fetch = MarkdownImageStore.RemoteFetch()
        let task = URLSession.shared.dataTask(with: url)
        var followed: URLRequest??
        fetch.urlSession(URLSession.shared, task: task, willPerformHTTPRedirection: response(302, type: "text/html"),
                         newRequest: URLRequest(url: URL(string: "http://example.com/a.png")!)) { followed = .some($0) }
        #expect(followed == .some(nil))
        let next = URLRequest(url: URL(string: "https://cdn.example.com/a.png")!)
        fetch.urlSession(URLSession.shared, task: task, willPerformHTTPRedirection: response(302, type: "text/html"),
                         newRequest: next) { followed = .some($0) }
        #expect(followed == .some(next))
    }
    #endif

    // MARK: Saving

    @Test func previewIsSavedOnlyWhenTheOriginalCannotBeObtained() async {
        let preview = Data([9]).base64EncodedString()
        var loads = 0
        let loaded = await HCPhotoLibrarySaver.attachmentSaveBytes(
            loadedOriginal: Data([1]), hasOriginal: true, previewBase64: preview) { loads += 1; return nil }
        #expect(loaded.0 == Data([1]) && !loaded.1 && loads == 0)
        let fetched = await HCPhotoLibrarySaver.attachmentSaveBytes(
            loadedOriginal: nil, hasOriginal: true, previewBase64: preview) { loads += 1; return Data([2]) }
        #expect(fetched.0 == Data([2]) && !fetched.1 && loads == 1)
        let fallback = await HCPhotoLibrarySaver.attachmentSaveBytes(
            loadedOriginal: nil, hasOriginal: true, previewBase64: preview) { nil }
        #expect(fallback.0 == Data([9]) && fallback.1)
        let noOriginal = await HCPhotoLibrarySaver.attachmentSaveBytes(
            loadedOriginal: nil, hasOriginal: false, previewBase64: preview) { loads += 1; return Data([3]) }
        #expect(noOriginal.0 == Data([9]) && !noOriginal.1 && loads == 1)
    }

    @Test func repeatedSaveTapsRunOnce() async {
        let toasts = Toasts()
        let fetch = HeldFetch()
        let key = "test-\(UUID())"
        let first = Task {
            await HCPhotoLibrarySaver.saveOnce(key: key, toast: { toasts.messages.append($0) }, {
                toasts.produced += 1
                return (await fetch.fetch(Data([1])), false)
            }, save: { _, _, _ in toasts.saved += 1 })
        }
        var spins = 0
        while await fetch.calls == 0, spins < 1_000 { spins += 1; await Task.yield() }
        await HCPhotoLibrarySaver.saveOnce(key: key, toast: { toasts.messages.append($0) }, {
            toasts.produced += 1; return (Data([1]), false)
        }, save: { _, _, _ in toasts.saved += 1 })
        #expect(toasts.produced == 1)
        #expect(toasts.messages == ["正在保存…"])
        await fetch.open()
        await first.value
        #expect(toasts.saved == 1)
        // Once finished, the same image can be saved again.
        await HCPhotoLibrarySaver.saveOnce(key: key, toast: { toasts.messages.append($0) }, {
            toasts.produced += 1; return (Data([1]), false)
        }, save: { _, _, _ in toasts.saved += 1 })
        #expect(toasts.produced == 2 && toasts.saved == 2)
    }

    // MARK: Share format

    @Test func shareFormatIsSniffedFromBytes() {
        typealias F = HCShareableImageTransfer.Format
        #expect(F.sniff(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) == .png)
        #expect(F.sniff(Data([0xFF, 0xD8, 0xFF, 0xE0])) == .jpeg)
        #expect(F.sniff(Data("GIF89a".utf8)) == .gif)
        #expect(F.sniff(Data("RIFF\u{0}\u{0}\u{0}\u{0}WEBPVP8 ".utf8)) == .webp)
        #expect(F.sniff(Data([0, 0, 0, 0x18]) + Data("ftypheic".utf8)) == .heic)
        #expect(F.sniff(Data([0, 0, 0, 0x1C]) + Data("ftypavif".utf8)) == .avif)
        #expect(F.sniff(Data([0, 0, 0, 0x1C]) + Data("ftypmif1".utf8)) == .heif)
        #expect(F.sniff(Data([0, 0, 0, 0x1C]) + Data("ftypmif1\u{0}\u{0}\u{0}\u{0}mif1avifmiaf".utf8)) == .avif)
        #expect(F.sniff(Data([1, 2, 3])) == .jpeg)
        #expect(F.fromMimeType("image/gif") == .gif)
        #expect(F.fromMimeType("image/heif") == .heif)
        #expect(F.fromMimeType("image/avif") == .avif)
        #expect(F.fromMimeType(nil) == .jpeg)
    }
}
