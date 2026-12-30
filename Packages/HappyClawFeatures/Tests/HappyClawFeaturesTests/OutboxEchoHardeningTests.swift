import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

private final class EchoHardeningCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerCredentials?

    init(_ initial: ServerCredentials? = nil) {
        self.stored = initial
    }

    func save(_ credentials: ServerCredentials) throws {
        lock.withLock { stored = credentials }
    }

    func load() -> ServerCredentials? {
        lock.withLock { stored }
    }

    func clear() {
        lock.withLock { stored = nil }
    }
}

private func echoJSONResponse(url: URL, status: Int = 200, body: String) -> (Data, HTTPURLResponse) {
    let resp = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
    )!
    return (Data(body.utf8), resp)
}

private final class EchoRequestRecorder: @unchecked Sendable {
    private let lock = NSLock()
    var sentClientIds: [String] = []
    var dispatchedOnDiskDuringRequest: Bool?

    func record(clientId: String, dispatchedOnDisk: Bool?) {
        lock.withLock {
            sentClientIds.append(clientId)
            dispatchedOnDiskDuringRequest = dispatchedOnDisk
        }
    }
}

private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var signalled = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func signal() {
        let toResume: [CheckedContinuation<Void, Never>] = lock.withLock {
            signalled = true
            let current = waiters
            waiters.removeAll()
            return current
        }
        for waiter in toResume { waiter.resume() }
    }

    func wait() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if signalled { return true }
                waiters.append(cont)
                return false
            }
            if resumeNow { cont.resume() }
        }
    }
}

@Suite("Outbox same-text echo & hasDispatched hardening", .timeLimit(.minutes(1)))
@MainActor
struct OutboxEchoHardeningTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-outbox-echo-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suiteName = "io.happyclaw.outbox.echo.tests.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        return (defaults, suiteName)
    }

    @Test("Legacy outbox JSON without hasDispatched decodes safely with hasDispatched == false")
    func legacyManifestWithoutHasDispatchedDecodesBackwardCompatibly() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let refSeconds = now.addingTimeInterval(-30).timeIntervalSinceReferenceDate
        let legacyJSON = """
        {
          "version": 1,
          "items": [
            {
              "id": "legacy-cid-1",
              "sessionKey": "web:ws#agent:s1",
              "content": "继续",
              "attachments": [],
              "mode": "queue",
              "timestamp": "2026-12-26T00:00:00Z",
              "createdAt": \(refSeconds),
              "wasSending": false,
              "autoRetryCount": 0,
              "canAutoRetry": true
            }
          ]
        }
        """
        let manifestURL = dir.appendingPathComponent("outbox.json", isDirectory: false)
        try Data(legacyJSON.utf8).write(to: manifestURL)

        let restored = try HCMessageOutboxStore.load(in: dir, now: now)
        #expect(restored.count == 1)
        let item = try #require(restored.first)
        #expect(item.id == "legacy-cid-1")
        #expect(item.hasDispatched == false)
        #expect(item.hiddenByTextEcho == false)
    }

    @Test("Offline message is never swallowed by same-text echo from another device and sends on reconnect")
    func offlineMessageSurvivesSameTextEchoAndDeliversOnReconnect() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let transport = StubHTTPTransport()
        final class OnlineFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var value = false
            var isOnline: Bool {
                get { lock.withLock { value } }
                set { lock.withLock { value = newValue } }
            }
        }
        let network = OnlineFlag()
        let recorder = EchoRequestRecorder()
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let store = AppStore(
            keychain: EchoHardeningCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            outboxDirectory: dir,
            outboxRetryDelays: [],
            isNetworkSatisfied: { network.isOnline },
            now: { now },
            autoRestore: false,
            enableWebSocket: false
        )
        let baseURL = try #require(URL(string: "https://example.test"))
        let key = "web:ws#agent:s1"
        store.apiClient = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok", transport: transport)
        store.activateIdentity(serverURL: baseURL.absoluteString, username: "alice")
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "u-alice", username: "alice"))
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:ws"
        store.selectedSessionId = "s1"

        let outboxDirForHandler = store.outboxDirectory
        transport.handler = { req in
            let url = try #require(req.url)
            if url.path == "/api/messages" {
                let body = req.httpBody ?? Data()
                let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                let cid = json?["clientMessageId"] as? String ?? ""
                // Verify `hasDispatched = true` was persisted to disk BEFORE the HTTP request left.
                let onDisk = try HCMessageOutboxStore.load(in: outboxDirForHandler, now: now)
                recorder.record(clientId: cid, dispatchedOnDisk: onDisk.first(where: { $0.id == cid })?.hasDispatched)
                return echoJSONResponse(
                    url: url,
                    body: #"{"messageId":"srv-mine","timestamp":"2026-12-26T00:05:00Z","disposition":"started"}"#
                )
            }
            return echoJSONResponse(url: url, body: "{}")
        }

        // 1. Write and queue "继续" while offline -> never dispatched.
        let offlinePending = PendingOutgoingMessage(
            id: "cid-offline-1",
            sessionKey: key,
            content: "继续",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-26T00:01:00Z",
            createdAt: now,
            isSending: false
        )
        let deliveredOffline = await store.enqueueOutgoing(offlinePending)
        #expect(!deliveredOffline)
        #expect(recorder.sentClientIds.isEmpty)
        #expect(store.pendingOutgoing["cid-offline-1"]?.hasDispatched == false)
        let persistedOffline = try HCMessageOutboxStore.load(in: store.outboxDirectory, now: now)
        #expect(persistedOffline.first?.hasDispatched == false)

        // 2. Computer sends the exact same text "继续" (no clientMessageId); arrives via WS AND REST reconcile.
        let computerEcho = ChatMessage(
            id: "srv-computer-1",
            chatJid: key,
            sender: "u-alice",
            senderName: "Alice",
            content: "继续",
            timestamp: "2026-12-26T00:02:00Z",
            isFromMe: false,
            clientMessageId: nil
        )
        store.reconcileIncomingMessage(computerEcho, in: key)
        _ = store.reconcileLatestMessagesPage(fresh: [computerEcho], hasMore: false, for: key)

        // Offline entry must remain intact, visible, and undispatched.
        let surviving = try #require(store.pendingOutgoing["cid-offline-1"])
        #expect(surviving.hasDispatched == false)
        #expect(surviving.hiddenByTextEcho == false)
        #expect(store.activeMessages.contains(where: { $0.id == "cid-offline-1" }))

        // 3. Network returns -> outbox persists hasDispatched=true before HTTP POST and delivers the message.
        network.isOnline = true
        await store.drainPendingOutbox(forSessionKey: key, now: { now })

        #expect(recorder.sentClientIds == ["cid-offline-1"])
        #expect(recorder.dispatchedOnDiskDuringRequest == true)
        #expect(store.pendingOutgoing["cid-offline-1"] == nil)
    }

    @Test("Failed HTTP send recovers its bubble even after an untagged same-text echo temporarily hid it")
    func failedSendRecoversBubbleAfterTemporaryTextEchoHide() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let transport = StubHTTPTransport()
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let store = AppStore(
            keychain: EchoHardeningCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            outboxDirectory: dir,
            outboxRetryDelays: [],
            isNetworkSatisfied: { true },
            now: { now },
            autoRestore: false,
            enableWebSocket: false
        )
        let baseURL = try #require(URL(string: "https://example.test"))
        let key = "web:ws#agent:s1"
        store.apiClient = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok", transport: transport)
        store.activateIdentity(serverURL: baseURL.absoluteString, username: "alice")
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "u-alice", username: "alice"))
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:ws"
        store.selectedSessionId = "s1"

        // Use deterministic gates to pause the HTTP request while we inject an untagged same-text WS echo.
        let requestStarted = AsyncGate()
        let releaseRequest = AsyncGate()

        transport.handler = { req in
            let url = try #require(req.url)
            if url.path == "/api/messages" {
                requestStarted.signal()
                await releaseRequest.wait()
                // Simulate a non-retryable 400 failure after the untagged echo arrived mid-flight.
                return echoJSONResponse(url: url, status: 400, body: #"{"error":"invalid state"}"#)
            }
            return echoJSONResponse(url: url, body: "{}")
        }

        let pending = PendingOutgoingMessage(
            id: "cid-inflight-1",
            sessionKey: key,
            content: "继续",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-26T00:01:00Z",
            createdAt: now,
            isSending: false
        )

        let sendTask = Task { @MainActor in
            await store.enqueueOutgoing(pending)
        }

        await requestStarted.wait()
        #expect(store.pendingOutgoing["cid-inflight-1"]?.hasDispatched == true)
        #expect(store.pendingOutgoing["cid-inflight-1"]?.isSending == true)

        // Untagged same-text echo arrives mid-flight -> temporarily hides bubble, does NOT delete entry.
        let untaggedEcho = ChatMessage(
            id: "srv-other-device",
            chatJid: key,
            sender: "u-alice",
            senderName: "Alice",
            content: "继续",
            timestamp: "2026-12-26T00:01:01Z",
            isFromMe: false,
            clientMessageId: nil
        )
        store.reconcileIncomingMessage(untaggedEcho, in: key)
        #expect(store.pendingOutgoing["cid-inflight-1"] != nil)
        #expect(store.pendingOutgoing["cid-inflight-1"]?.hiddenByTextEcho == true)
        #expect(!store.activeMessages.contains(where: { $0.id == "cid-inflight-1" }))

        // Now let the HTTP POST fail -> error must be surfaced and the pending bubble must reappear!
        releaseRequest.signal()
        let delivered = await sendTask.value

        #expect(!delivered)
        let failed = try #require(store.pendingOutgoing["cid-inflight-1"])
        #expect(failed.hiddenByTextEcho == false)
        #expect(failed.isSending == false)
        #expect(failed.error != nil)
        #expect(store.activeMessages.contains(where: { $0.id == "cid-inflight-1" && $0.deliveryStatus == "failed" }))
    }

    @Test("Cold-start LocalOutboxEntry merge preserves hasDispatched and assistant echoes never match untagged pending")
    func coldStartMergePreservesHasDispatchedAndRejectsAssistantEcho() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let key = "web:ws#agent:s1"

        // 1. Round-trip LocalOutboxEntry preserves hasDispatched.
        let dispatched = PendingOutgoingMessage(
            id: "cid-sql-1",
            sessionKey: key,
            content: "继续",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-26T00:00:00Z",
            createdAt: now,
            isSending: false,
            hasDispatched: true
        )
        let restoredFromSQL = dispatched.asLocalOutboxEntry().asPendingOutgoingMessage(now: now)
        #expect(restoredFromSQL.hasDispatched == true)

        // 2. loadPersistedOutbox(mergeIntoExisting: true) promotes hasDispatched from outbox.json onto SQLite entry.
        let store = AppStore(
            keychain: EchoHardeningCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            outboxDirectory: dir,
            now: { now },
            autoRestore: false,
            enableWebSocket: false
        )
        store.activateIdentity(serverURL: "https://example.test", username: "alice")
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "u-alice", username: "alice"))
        var preSQLite = dispatched
        preSQLite.hasDispatched = false
        store.pendingOutgoing[dispatched.id] = preSQLite
        HCMessageOutboxStore.saveSync([dispatched], in: store.outboxDirectory, ownerUserId: "u-alice")

        store.loadPersistedOutbox(now: now, mergeIntoExisting: true)
        #expect(store.pendingOutgoing[dispatched.id]?.hasDispatched == true)

        // 3. Assistant message (isFromMe == true) with identical text never matches even when currentUserId is nil.
        var inFlight = dispatched
        inFlight.isSending = true
        let assistantEcho = ChatMessage(
            id: "srv-assistant",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "继续",
            timestamp: "2026-12-26T00:00:01Z",
            isFromMe: true,
            clientMessageId: nil
        )
        #expect(
            PendingOutgoingMessage.matchUntaggedEcho(
                assistantEcho,
                in: [inFlight.id: inFlight],
                sessionKey: key,
                currentUserId: nil
            ) == nil
        )
    }

    @Test("401 unauthorized and retryable 503 recovery clear hiddenByTextEcho and settle on dedup replay")
    func unauthorizedAndRetryableFailureClearHiddenByTextEcho() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let transport = StubHTTPTransport()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let key = "web:ws#agent:s1"
        let baseURL = try #require(URL(string: "https://example.test"))

        let store = AppStore(
            keychain: EchoHardeningCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            outboxDirectory: dir,
            outboxRetryDelays: [],
            isNetworkSatisfied: { true },
            now: { now },
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok", transport: transport)
        store.activateIdentity(serverURL: baseURL.absoluteString, username: "alice")
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "u-alice", username: "alice"))
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:ws"
        store.selectedSessionId = "s1"

        // Case A: transient 503 after untagged echo -> bubble reappears, manual retry reuses clientMessageId and settles on dedup.
        final class AttemptCounter: @unchecked Sendable {
            private let lock = NSLock()
            var count = 0
            func next() -> Int { lock.withLock { count += 1; return count } }
        }
        let attempts = AttemptCounter()
        let firstStarted = AsyncGate()
        let releaseFirst = AsyncGate()

        transport.handler = { req in
            let url = try #require(req.url)
            if url.path == "/api/messages" {
                let n = attempts.next()
                if n == 1 {
                    firstStarted.signal()
                    await releaseFirst.wait()
                    return echoJSONResponse(url: url, status: 503, body: #"{"error":"unavailable"}"#)
                }
                return echoJSONResponse(
                    url: url,
                    body: #"{"messageId":"srv-dedup","timestamp":"2026-12-26T00:02:00Z","deduplicated":true}"#
                )
            }
            return echoJSONResponse(url: url, body: #"{"messages":[],"hasMore":false}"#)
        }

        let pending = PendingOutgoingMessage(
            id: "cid-retry-1",
            sessionKey: key,
            content: "重试测试",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-26T00:01:00Z",
            createdAt: now,
            isSending: false
        )
        let firstSend = Task { @MainActor in await store.enqueueOutgoing(pending) }
        await firstStarted.wait()

        store.reconcileIncomingMessage(
            ChatMessage(
                id: "srv-echo",
                chatJid: key,
                sender: "u-alice",
                senderName: "Alice",
                content: "重试测试",
                timestamp: "2026-12-26T00:01:01Z",
                isFromMe: false,
                clientMessageId: nil
            ),
            in: key
        )
        #expect(store.pendingOutgoing["cid-retry-1"]?.hiddenByTextEcho == true)

        releaseFirst.signal()
        let firstOK = await firstSend.value
        #expect(!firstOK)
        #expect(store.pendingOutgoing["cid-retry-1"]?.hiddenByTextEcho == false)
        #expect(store.pendingOutgoing["cid-retry-1"]?.canAutoRetry == true)

        await store.retryPendingMessage("cid-retry-1")
        #expect(store.pendingOutgoing["cid-retry-1"] == nil)

        // Case B: 401 unauthorized after untagged echo -> clears hiddenByTextEcho and keeps entry on disk.
        let unauthStarted = AsyncGate()
        let releaseUnauth = AsyncGate()
        transport.handler = { req in
            let url = try #require(req.url)
            if url.path == "/api/messages" {
                unauthStarted.signal()
                await releaseUnauth.wait()
                return echoJSONResponse(url: url, status: 401, body: #"{"error":"unauthorized"}"#)
            }
            return echoJSONResponse(url: url, body: "{}")
        }

        let unauthPending = PendingOutgoingMessage(
            id: "cid-401-1",
            sessionKey: key,
            content: "认证过期",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-26T00:03:00Z",
            createdAt: now,
            isSending: false
        )
        let unauthSend = Task { @MainActor in await store.enqueueOutgoing(unauthPending) }
        await unauthStarted.wait()

        store.reconcileIncomingMessage(
            ChatMessage(
                id: "srv-echo-401",
                chatJid: key,
                sender: "u-alice",
                senderName: "Alice",
                content: "认证过期",
                timestamp: "2026-12-26T00:03:01Z",
                isFromMe: false,
                clientMessageId: nil
            ),
            in: key
        )
        #expect(store.pendingOutgoing["cid-401-1"]?.hiddenByTextEcho == true)

        let aliceOutboxDir = store.outboxDirectory
        releaseUnauth.signal()
        _ = await unauthSend.value
        let saved401 = try HCMessageOutboxStore.load(in: aliceOutboxDir, now: now)
        let restored401 = try #require(saved401.first(where: { $0.id == "cid-401-1" }))
        #expect(restored401.hasDispatched == true)
        #expect(restored401.hiddenByTextEcho == false)
    }

    @Test("Lazy attachment send keeps hasDispatched false on missing attachment and persists true before POST when loaded")
    func lazyAttachmentSendMarksHasDispatchedOnlyAfterLoad() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let transport = StubHTTPTransport()
        let recorder = EchoRequestRecorder()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let key = "web:ws#agent:s1"
        let baseURL = try #require(URL(string: "https://example.test"))

        let store = AppStore(
            keychain: EchoHardeningCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            outboxDirectory: dir,
            outboxRetryDelays: [],
            isNetworkSatisfied: { true },
            now: { now },
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok", transport: transport)
        store.activateIdentity(serverURL: baseURL.absoluteString, username: "alice")
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "u-alice", username: "alice"))
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:ws"
        store.selectedSessionId = "s1"

        let outboxDirForHandler = store.outboxDirectory
        transport.handler = { req in
            let url = try #require(req.url)
            if url.path == "/api/messages" {
                let onDisk = try HCMessageOutboxStore.load(in: outboxDirForHandler, now: now)
                let cid = (try? JSONSerialization.jsonObject(with: req.httpBody ?? Data()) as? [String: Any])?["clientMessageId"] as? String ?? ""
                recorder.record(clientId: cid, dispatchedOnDisk: onDisk.first(where: { $0.id == cid })?.hasDispatched)
                return echoJSONResponse(url: url, body: #"{"messageId":"srv-att-1","timestamp":"2026-12-26T00:05:00Z"}"#)
            }
            return echoJSONResponse(url: url, body: "{}")
        }

        // Case 1: Missing staged attachment file -> fails before HTTP POST, hasDispatched remains false.
        let missingRef = OutboxAttachmentRef(id: "a-missing", type: "image", mimeType: "image/png", fileName: "gone.png", fileKey: "missing.b64")
        let brokenPending = PendingOutgoingMessage(
            id: "cid-lazy-missing",
            sessionKey: key,
            content: "带图消息",
            attachments: [],
            persistedAttachmentRefs: [missingRef],
            mode: .queue,
            timestamp: "2026-12-26T00:01:00Z",
            createdAt: now,
            isSending: false
        )
        store.pendingOutgoing[brokenPending.id] = brokenPending
        await store.drainPendingOutbox(forSessionKey: key, now: { now })
        #expect(recorder.sentClientIds.isEmpty)
        #expect(store.pendingOutgoing["cid-lazy-missing"]?.hasDispatched == false)
        store.discardPendingMessage("cid-lazy-missing")

        // Case 2: Valid staged attachment on disk -> loads lazily, persists hasDispatched=true before HTTP POST, then succeeds.
        let att = OutgoingImageAttachment(id: "a-ok", data: "aGVsbG8=", mimeType: "image/png", fileName: "ok.png")
        let refs = try await HCMessageOutboxStore.stageAttachments(for: "cid-lazy-ok", attachments: [att], in: store.outboxDirectory)
        let lazyPending = PendingOutgoingMessage(
            id: "cid-lazy-ok",
            sessionKey: key,
            content: "带图消息",
            attachments: [],
            persistedAttachmentRefs: refs,
            mode: .queue,
            timestamp: "2026-12-26T00:02:00Z",
            createdAt: now,
            isSending: false
        )
        store.pendingOutgoing[lazyPending.id] = lazyPending
        HCMessageOutboxStore.saveSync([lazyPending], in: store.outboxDirectory, ownerUserId: "u-alice")
        HCMessageOutboxStore.releaseStagedAttachments(refs, in: store.outboxDirectory)

        await store.drainPendingOutbox(forSessionKey: key, now: { now })
        #expect(recorder.sentClientIds == ["cid-lazy-ok"])
        #expect(recorder.dispatchedOnDiskDuringRequest == true)
        #expect(store.pendingOutgoing["cid-lazy-ok"] == nil)
    }
}
