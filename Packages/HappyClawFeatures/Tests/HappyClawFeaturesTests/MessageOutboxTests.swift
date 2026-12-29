import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import Testing
import HappyClawFeatureSupport
import HappyClawSession

private final class OutboxTestCredentialStore: CredentialStoring, @unchecked Sendable {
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

private func outboxJSONResponse(url: URL, status: Int = 200, body: String) -> (HTTPURLResponse, Data) {
    let resp = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
    )!
    return (resp, Data(body.utf8))
}

private func readRequestBody(_ req: URLRequest) -> Data {
    if let body = req.httpBody { return body }
    guard let stream = req.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var bytes = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        bytes.append(contentsOf: buffer.prefix(count))
    }
    return bytes
}

@Suite("MessageOutbox", .timeLimit(.minutes(1)))
@MainActor
struct MessageOutboxTests {
    private let transport = StubHTTPTransport()

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-outbox-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suiteName = "io.happyclaw.outbox.tests.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        return (defaults, suiteName)
    }

    @Test("Outbox store externalizes attachments, cleans up on empty save, enforces 24h/7d windows and orphan GC")
    func outboxStoreLifecycleAndGC() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let att = OutgoingImageAttachment(id: "att-1", data: "aGVsbG8taW1hZ2U=", mimeType: "image/png", fileName: "shot.png")
        let quote = ChatMessage(
            id: "q-1",
            chatJid: "web:ws#agent:s1",
            sender: "assistant",
            senderName: "HappyClaw",
            content: "quoted text",
            timestamp: "2026-12-06T00:00:00Z",
            isFromMe: true
        )

        let freshInFlight = PendingOutgoingMessage(
            id: "11111111-1111-1111-1111-111111111111",
            sessionKey: "web:ws#agent:s1",
            content: "in-flight before kill",
            attachments: [att],
            mode: .queue,
            timestamp: "2026-12-06T01:00:00Z",
            createdAt: now.addingTimeInterval(-60),
            isSending: true,
            quotedReply: quote,
            draftText: "in-flight before kill"
        )
        let expired25h = PendingOutgoingMessage(
            id: "22222222-2222-2222-2222-222222222222",
            sessionKey: "web:ws#agent:s1",
            content: "older than 24h",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-05T00:00:00Z",
            createdAt: now.addingTimeInterval(-(25 * 3600)),
            isSending: false
        )
        let pruned8d = PendingOutgoingMessage(
            id: "33333333-3333-3333-3333-333333333333",
            sessionKey: "web:ws#agent:s1",
            content: "older than 7d",
            attachments: [],
            mode: .queue,
            timestamp: "2026-11-28T00:00:00Z",
            createdAt: now.addingTimeInterval(-(8 * 24 * 3600)),
            isSending: false
        )

        HCMessageOutboxStore.saveSync([freshInFlight, expired25h, pruned8d], in: dir)

        // Drop an orphan file into attachments/ to verify GC removes it on load.
        let orphanURL = dir.appendingPathComponent("attachments/orphan.b64", isDirectory: false)
        try Data("orphan".utf8).write(to: orphanURL)

        let restored = try HCMessageOutboxStore.load(in: dir, now: now)
        #expect(restored.count == 2)
        #expect(!FileManager.default.fileExists(atPath: orphanURL.path))

        let first = try #require(restored.first { $0.id == freshInFlight.id })
        #expect(!first.isSending)
        #expect(first.canAutoRetry)
        // Startup load keeps attachments lazy (metadata refs only) instead of reading base64 on @MainActor.
        #expect(first.attachments.isEmpty)
        #expect(first.persistedAttachmentRefs.count == 1)
        let lazyLoaded = try HCMessageOutboxStore.loadAttachmentsSync(first.persistedAttachmentRefs, in: dir)
        #expect(lazyLoaded == [att])
        #expect(first.quotedReply?.id == "q-1")
        #expect(first.draftText == "in-flight before kill")

        // Outbox directory and manifest are excluded from iCloud backups.
        let dirValues = try dir.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(dirValues.isExcludedFromBackup == true)
        let manifestValues = try dir.appendingPathComponent("outbox.json").resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(manifestValues.isExcludedFromBackup == true)

        let second = try #require(restored.first { $0.id == expired25h.id })
        #expect(!second.canAutoRetry)

        // Clearing all pending entries removes outbox.json and attachments/ completely (0-byte steady state).
        HCMessageOutboxStore.saveSync([], in: dir)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("outbox.json").path))
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("attachments").path))
    }

    @Test("App restart replays persisted clientMessageId without duplicate execution and clears restored draft")
    func restartReplaysClientMessageIdAndHandlesDeduplicatedAck() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let outboxRoot = try makeTempDir()
        let cacheRoot = try makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: outboxRoot)
            try? FileManager.default.removeItem(at: cacheRoot)
        }

        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")
        let keychain = OutboxTestCredentialStore(creds)
        let sentClientIds = LockedBox<[String]>([])
        let failMessages = LockedBox(true)

        transport.responseHandler = { req in
            switch req.url?.path {
            case "/api/auth/me":
                return outboxJSONResponse(url: req.url!, body: #"{"user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#)
            case "/api/groups":
                return outboxJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:ios":{"name":"Home","folder":"main","is_my_home":true}},"sessions_by_group":{"web:ios":[{"id":"s1","name":"Main","isDefault":true}]}}"#
                )
            case "/api/messages":
                let body = readRequestBody(req)
                if let json = try? JSONDecoder().decode(HCJSON.self, from: body) {
                    let cid = json["clientMessageId"].string
                    if !cid.isEmpty { sentClientIds.withLock { $0.append(cid) } }
                }
                if failMessages.value {
                    throw URLError(.notConnectedToInternet)
                }
                return outboxJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"messageId":"srv-msg-1","timestamp":"2026-12-06T10:00:00Z","disposition":"started","runId":"old-run-1","deduplicated":true}"#
                )
            case "/api/groups/web:ios/messages":
                return outboxJSONResponse(
                    url: req.url!,
                    body: #"{"messages":[{"id":"srv-msg-1","chat_jid":"web:ios#agent:s1","sender":"u1","sender_name":"alice","content":"跨重启不重复","timestamp":"2026-12-06T10:00:00Z","is_from_me":false}],"hasMore":false}"#
                )
            case "/api/follow-ups":
                return outboxJSONResponse(url: req.url!, body: #"{"items":[]}"#)
            default:
                return outboxJSONResponse(url: req.url!, body: "{}")
            }
        }

        // 1. Process 1 sends message while offline -> persisted to disk with its clientMessageId.
        let store1 = AppStore(
            keychain: keychain,
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheRoot,
            outboxDirectory: outboxRoot,
            outboxRetryDelays: [],
            autoRestore: false,
            enableWebSocket: false
        )
        await store1.restoreSavedSessionNow()
        store1.selectedWorkspaceJid = "web:ios"
        store1.selectedSessionId = "s1"
        store1.composerText = "跨重启不重复"
        let firstSent = await store1.sendCurrentDraft()
        #expect(!firstSent)
        let originalPending = try #require(store1.pendingOutgoing.values.first)
        let originalId = originalPending.id
        #expect(sentClientIds.value == [originalId])

        // 2. Simulate process restart: brand-new AppStore with same keychain/defaults/outboxRoot.
        // Server is now reachable and responds with `deduplicated: true`.
        failMessages.value = false
        let store2 = AppStore(
            keychain: keychain,
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheRoot,
            outboxDirectory: outboxRoot,
            outboxRetryDelays: [],
            autoRestore: false,
            enableWebSocket: false
        )
        await store2.restoreSavedSessionNow()
        for task in store2.sharedData.outboxDrainTasks.values { await task.value }

        // 3. Same clientMessageId was replayed; outbox & draft are cleared; no stuck streaming spinner.
        let recorded = sentClientIds.value
        #expect(recorded.count == 2)
        #expect(recorded[0] == originalId)
        #expect(recorded[1] == originalId)
        #expect(store2.pendingOutgoing.isEmpty)
        #expect(store2.composerText.isEmpty)
        #expect(store2.activeRunIdBySessionKey[SessionAddress.runtimeJid(workspaceJid: "web:ios", sessionId: "s1")] == nil)
        #expect(try HCMessageOutboxStore.load(in: store2.outboxDirectory).isEmpty)
    }

    @Test("Transient 503 triggers automatic backoff retry reusing clientMessageId")
    func transientServerErrorTriggersBackoffRetry() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let outboxRoot = try makeTempDir()
        let cacheRoot = try makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: outboxRoot)
            try? FileManager.default.removeItem(at: cacheRoot)
        }

        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")
        let clientIds = LockedBox<[String]>([])
        let attempts = LockedBox(0)

        transport.responseHandler = { req in
            switch req.url?.path {
            case "/api/auth/me":
                return outboxJSONResponse(url: req.url!, body: #"{"user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#)
            case "/api/groups":
                return outboxJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:ios":{"name":"Home","folder":"main","is_my_home":true}},"sessions_by_group":{"web:ios":[{"id":"s1","name":"Main","isDefault":true}]}}"#
                )
            case "/api/messages":
                let body = readRequestBody(req)
                if let json = try? JSONDecoder().decode(HCJSON.self, from: body) {
                    let cid = json["clientMessageId"].string
                    if !cid.isEmpty { clientIds.withLock { $0.append(cid) } }
                }
                let current = attempts.withLock {
                    $0 += 1
                    return $0
                }
                if current <= 2 {
                    return outboxJSONResponse(url: req.url!, status: 503, body: #"{"error":"service unavailable"}"#)
                }
                return outboxJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"messageId":"srv-msg-2","timestamp":"2026-12-06T10:05:00Z","disposition":"started","runId":"run-2"}"#
                )
            default:
                return outboxJSONResponse(url: req.url!, body: "{}")
            }
        }

        let store = AppStore(
            keychain: OutboxTestCredentialStore(creds),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheRoot,
            outboxDirectory: outboxRoot,
            outboxRetryDelays: [.milliseconds(20), .milliseconds(40)],
            isNetworkSatisfied: { true },
            autoRestore: false,
            enableWebSocket: false
        )
        await store.restoreSavedSessionNow()
        store.selectedWorkspaceJid = "web:ios"
        store.selectedSessionId = "s1"
        store.composerText = "弱网自动重发"

        let initialResult = await store.sendCurrentDraft()
        #expect(!initialResult)
        let pendingId = try #require(store.pendingOutgoing.values.first?.id)
        #expect(store.pendingOutgoing[pendingId]?.isWaitingAutoRetry == true)

        // Wait for the fast backoff retries (20ms + 40ms) to complete.
        for _ in 0..<40 {
            if store.pendingOutgoing.isEmpty { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        #expect(store.pendingOutgoing.isEmpty)
        let ids = clientIds.value
        #expect(ids.count == 3)
        #expect(Set(ids) == [pendingId])
    }

    @Test("Offline sends wait without issuing HTTP requests and drain in FIFO order upon network restore")
    func offlineWaitAndNetworkRestoredFIFODrain() async throws {
        var online = false
        let sent = LockedBox<[(id: String, content: String)]>([])

        try await withStore(delays: [.seconds(60)], isNetworkSatisfied: { online }) { store, _ in
            transport.responseHandler = { req in
                guard req.url?.path == "/api/messages" else {
                    return outboxJSONResponse(url: req.url!, body: #"{"messages":[],"items":[]}"#)
                }
                let json = try JSONDecoder().decode(HCJSON.self, from: readRequestBody(req))
                sent.withLock { $0.append((json["clientMessageId"].string, json["content"].string)) }
                return outboxJSONResponse(url: req.url!, body: #"{"success":true,"messageId":"m-ok","disposition":"started"}"#)
            }

            store.composerText = "first-offline"
            #expect(await store.sendCurrentDraft() == false)
            let first = try #require(store.pendingOutgoing.values.first)
            #expect(first.isWaitingAutoRetry)
            #expect(first.canAutoRetry)

            store.composerText = "second-offline"
            #expect(await store.sendCurrentDraft() == false)
            let second = try #require(store.pendingOutgoing.values.first { $0.id != first.id })
            #expect(second.isWaitingAutoRetry)
            #expect(sent.value.isEmpty)

            // Network returns: handleNetworkPathRestored replays both in strict FIFO order with original IDs.
            online = true
            await store.handleNetworkPathRestored()

            #expect(store.pendingOutgoing.isEmpty)
            let delivered = sent.value
            #expect(delivered.map(\.id) == [first.id, second.id])
            #expect(delivered.map(\.content) == ["first-offline", "second-offline"])
        }
    }

    @Test("Per-session FIFO ordering blocks later messages behind a 4xx permanent failure until discarded")
    func perSessionFIFOOrderingAndPermanentFailure() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let outboxRoot = try makeTempDir()
        let cacheRoot = try makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: outboxRoot)
            try? FileManager.default.removeItem(at: cacheRoot)
        }

        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")
        let deliveredContents = LockedBox<[String]>([])

        transport.responseHandler = { req in
            switch req.url?.path {
            case "/api/auth/me":
                return outboxJSONResponse(url: req.url!, body: #"{"user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#)
            case "/api/groups":
                return outboxJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:ios":{"name":"Home","folder":"main","is_my_home":true}},"sessions_by_group":{"web:ios":[{"id":"s1","name":"Main","isDefault":true}]}}"#
                )
            case "/api/messages":
                let body = readRequestBody(req)
                let content = (try? JSONDecoder().decode(HCJSON.self, from: body)["content"].string) ?? ""
                if content == "first-bad" {
                    return outboxJSONResponse(url: req.url!, status: 400, body: #"{"error":"invalid message"}"#)
                }
                deliveredContents.withLock { $0.append(content) }
                return outboxJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"messageId":"srv-second","timestamp":"2026-12-06T10:10:00Z","disposition":"started"}"#
                )
            default:
                return outboxJSONResponse(url: req.url!, body: "{}")
            }
        }

        let store = AppStore(
            keychain: OutboxTestCredentialStore(creds),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheRoot,
            outboxDirectory: outboxRoot,
            outboxRetryDelays: [.milliseconds(20)],
            autoRestore: false,
            enableWebSocket: false
        )
        await store.restoreSavedSessionNow()

        let now = Date()
        let key = SessionAddress.runtimeJid(workspaceJid: "web:ios", sessionId: "s1")
        let m1 = PendingOutgoingMessage(
            id: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
            sessionKey: key,
            content: "first-bad",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-06T10:09:00Z",
            createdAt: now.addingTimeInterval(-10),
            isSending: false
        )
        let m2 = PendingOutgoingMessage(
            id: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb",
            sessionKey: key,
            content: "second-ok",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-06T10:09:05Z",
            createdAt: now.addingTimeInterval(-5),
            isSending: false
        )
        store.pendingOutgoing = [m1.id: m1, m2.id: m2]
        store.persistPendingOutbox()

        await store.drainPendingOutbox(resetRetryBudget: true)

        // m1 failed with 400 -> non-retryable, and m2 MUST NOT jump ahead of m1.
        #expect(store.pendingOutgoing[m1.id]?.canAutoRetry == false)
        #expect(store.pendingOutgoing[m2.id] != nil)
        #expect(deliveredContents.value.isEmpty)

        // Discarding m1 unblocks m2 and delivers it automatically.
        store.discardPendingMessage(m1.id)
        for _ in 0..<40 {
            if store.pendingOutgoing.isEmpty { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(store.pendingOutgoing.isEmpty)
        #expect(deliveredContents.value == ["second-ok"])
    }

    @Test("Sign-out clears on-disk outbox while non-destructive identity switch preserves per-account outbox")
    func accountIsolationAndSignOutCleanup() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let outboxRoot = try makeTempDir()
        let cacheRoot = try makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: outboxRoot)
            try? FileManager.default.removeItem(at: cacheRoot)
        }

        let store = AppStore(
            keychain: OutboxTestCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheRoot,
            outboxDirectory: outboxRoot,
            autoRestore: false,
            enableWebSocket: false
        )
        store.serverURLString = "https://a.example.com"
        store.activateIdentity(serverURL: "https://a.example.com", username: "alice")
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "u1", username: "alice"))
        let dirA = try #require(store.outboxDirectory)
        let pendingA = PendingOutgoingMessage(
            id: "cccccccc-cccc-cccc-cccc-cccccccccccc",
            sessionKey: "web:ios#agent:s1",
            content: "server A message",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-06T10:15:00Z",
            isSending: false
        )
        store.pendingOutgoing = [pendingA.id: pendingA]
        store.persistPendingOutbox()
        #expect(try HCMessageOutboxStore.load(in: dirA).count == 1)

        // Non-destructive session close (e.g. server switch) hides in-memory state but keeps disk outbox.
        _ = store.closeAccountSession(reason: .cancelled)
        #expect(store.pendingOutgoing.isEmpty)
        #expect(try HCMessageOutboxStore.load(in: dirA).count == 1)

        // Switching to Server B sees no messages from Server A.
        store.serverURLString = "https://b.example.com"
        store.activateIdentity(serverURL: "https://b.example.com", username: "bob")
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "u2", username: "bob"))
        #expect(store.pendingOutgoing.isEmpty)

        // Switching back to Server A restores its outbox; explicit sign-out wipes it from disk.
        store.serverURLString = "https://a.example.com"
        store.activateIdentity(serverURL: "https://a.example.com", username: "alice")
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "u1", username: "alice"))
        #expect(store.pendingOutgoing[pendingA.id]?.content == "server A message")

        await store.signOut()
        #expect(store.pendingOutgoing.isEmpty)
        #expect(try HCMessageOutboxStore.load(in: dirA).isEmpty)
    }

    @Test("Manual resend of restored draft after restart reuses persisted clientMessageId; >24h entries never auto-replay")
    func manualResendAfterRestartAnd24hAutoReplayGuard() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let outboxRoot = try makeTempDir()
        let cacheRoot = try makeTempDir()
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: outboxRoot)
            try? FileManager.default.removeItem(at: cacheRoot)
        }

        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")
        let sentIds = LockedBox<[String]>([])

        transport.responseHandler = { req in
            switch req.url?.path {
            case "/api/auth/me":
                return outboxJSONResponse(url: req.url!, body: #"{"user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#)
            case "/api/groups":
                return outboxJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:ios":{"name":"Home","folder":"main","is_my_home":true}},"sessions_by_group":{"web:ios":[{"id":"s1","name":"Main","isDefault":true}]}}"#
                )
            case "/api/messages":
                let body = readRequestBody(req)
                if let json = try? JSONDecoder().decode(HCJSON.self, from: body) {
                    let cid = json["clientMessageId"].string
                    if !cid.isEmpty { sentIds.withLock { $0.append(cid) } }
                }
                return outboxJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"messageId":"srv-manual-1","timestamp":"2026-12-06T11:00:00Z","disposition":"started"}"#
                )
            default:
                return outboxJSONResponse(url: req.url!, body: "{}")
            }
        }

        let store = AppStore(
            keychain: OutboxTestCredentialStore(creds),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheRoot,
            outboxDirectory: outboxRoot,
            outboxRetryDelays: [],
            autoRestore: false,
            enableWebSocket: false
        )
        await store.restoreSavedSessionNow()

        let key = SessionAddress.runtimeJid(workspaceJid: "web:ios", sessionId: "s1")
        let expiredId = "dddddddd-dddd-dddd-dddd-dddddddddddd"
        let expired = PendingOutgoingMessage(
            id: expiredId,
            sessionKey: key,
            content: "too old to auto-replay",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-05T00:00:00Z",
            createdAt: Date().addingTimeInterval(-(25 * 3600)),
            isSending: false
        )
        HCMessageOutboxStore.saveSync([expired], in: store.outboxDirectory, ownerUserId: "u1")
        store.loadPersistedOutbox()
        await store.drainPendingOutbox(resetRetryBudget: true)

        // >24h entry must NOT be auto-replayed silently.
        #expect(sentIds.value.isEmpty)
        #expect(store.pendingOutgoing[expiredId]?.canAutoRetry == false)

        // Now test fresh persisted entry where user taps Retry on the restored outbox bubble.
        let freshId = "eeeeeeee-eeee-eeee-eeee-eeeeeeeeeeee"
        let fresh = PendingOutgoingMessage(
            id: freshId,
            sessionKey: key,
            content: "手动重发草稿",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-06T10:59:00Z",
            createdAt: Date().addingTimeInterval(-30),
            isSending: true,
            draftText: "手动重发草稿"
        )
        HCMessageOutboxStore.saveSync([fresh], in: store.outboxDirectory, ownerUserId: "u1")
        store.loadPersistedOutbox()
        store.selectedWorkspaceJid = "web:ios"
        store.selectedSessionId = "s1"

        await store.retryPendingMessage(freshId)
        #expect(sentIds.value == [freshId])
        #expect(store.pendingOutgoing.isEmpty)
        #expect(store.composerText.isEmpty)
    }

    private func withStore(
        delays: [Duration] = [],
        isNetworkSatisfied: (@MainActor () -> Bool)? = { true },
        now: (@Sendable () -> Date)? = nil,
        _ test: (AppStore, URL) async throws -> Void
    ) async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let root = try makeTempDir()
        let url = try #require(URL(string: "https://outbox.example.com"))
        let creds = ServerCredentials(serverURL: url.absoluteString, username: "alice", sessionToken: "tok.sig")
        let store = AppStore(keychain: OutboxTestCredentialStore(creds), userDefaults: defaults,
                             cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
                             stateCacheDirectory: root, outboxRetryDelays: delays,
                             isNetworkSatisfied: isNetworkSatisfied, now: now,
                             autoRestore: false, enableWebSocket: false)
        defer {
            store.cancelAllOutboxTasks()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        store.serverURLString = url.absoluteString
        store.activateIdentity(serverURL: url.absoluteString, username: creds.username)
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "u1", username: "alice"))
        store.apiClient = store.makeAPIClient(baseURL: url, sessionToken: creds.sessionToken)
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:ios"
        store.selectedSessionId = "s1"
        try await test(store, #require(store.outboxDirectory))
    }

    private func item(_ id: String, created: Date = Date(), session: String = "s1") -> PendingOutgoingMessage {
        PendingOutgoingMessage(id: id, sessionKey: SessionAddress.runtimeJid(workspaceJid: "web:ios", sessionId: session),
                               content: id, attachments: [], mode: .queue,
                               timestamp: ISO8601DateFormatter().string(from: created), createdAt: created, isSending: false)
    }

    @Test("Composer and manual retry cannot bypass a backing-off head")
    func liveFIFO() async throws {
        try await withStore(delays: [.seconds(60)]) { store, dir in
            let sent = LockedBox<[String]>([])
            transport.responseHandler = { req in
                let text = try JSONDecoder().decode(HCJSON.self, from: readRequestBody(req))["content"].string
                let count = sent.withLock { $0.append(text); return $0.count }
                return outboxJSONResponse(url: req.url!, status: count == 1 ? 503 : 200,
                                          body: #"{"success":true,"disposition":"sent"}"#)
            }
            store.composerText = "A"
            #expect(await store.sendCurrentDraft() == false)
            let head = try #require(store.pendingOutgoing.values.first)
            store.composerText = "B"
            await store.sendCurrentDraft()
            #expect(sent.value == ["A"])
            #expect(try HCMessageOutboxStore.load(in: dir).count == 2)
            let tail = try #require(store.pendingOutgoing.values.first { $0.content == "B" })
            await store.retryPendingMessage(tail.id)
            #expect(sent.value == ["A"])
            #expect(store.sharedData.outboxRetryTasks[head.sessionKey] != nil)
            await store.retryPendingMessage(head.id)
            #expect(sent.value == ["A", "A", "B"])
            #expect(store.pendingOutgoing.isEmpty)
        }
    }

    @Test("Attachment or manifest write failure stops POST and preserves the composer", arguments: ["attachments", "outbox.json"])
    func diskFailure(_ obstacle: String) async throws {
        try await withStore { store, dir in
            transport.responseHandler = { req in
                if req.url?.path == "/api/messages" { Issue.record("Sent without durable storage") }
                return outboxJSONResponse(url: req.url!, body: #"{"success":true}"#)
            }
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let path = dir.appendingPathComponent(obstacle)
            if obstacle == "attachments" {
                try Data().write(to: path)
            } else {
                try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            }
            store.composerText = "keep"
            store.composerAttachments = [OutgoingImageAttachment(data: "aA==")]
            #expect(await store.sendCurrentDraft() == false)
            #expect(store.composerText == "keep")
            #expect(store.composerAttachments.count == 1)
            #expect(store.chatError != nil)
            #expect(store.pendingOutgoing.isEmpty)
        }
    }

    @Test("Failed manifest replacement keeps the previous attachment files")
    func failedManifestGC() async throws {
        try await withStore { _, dir in
            let files = dir.appendingPathComponent("attachments")
            try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
            let old = files.appendingPathComponent("old.b64")
            try Data("aA==".utf8).write(to: old)
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("outbox.json"), withIntermediateDirectories: true)
            HCMessageOutboxStore.saveSync([item("new")], in: dir, ownerUserId: "u1")
            #expect(FileManager.default.fileExists(atPath: old.path))
        }
    }

    @Test("Same-second messages keep arrival order across restart")
    func sameSecond() async throws {
        try await withStore { store, dir in
            let start = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) - 2)
            let first = item("z", created: start.addingTimeInterval(0.1))
            let second = item("a", created: start.addingTimeInterval(0.9))
            HCMessageOutboxStore.saveSync([second, first], in: dir, ownerUserId: "u1")
            store.loadPersistedOutbox()
            let restored = try #require(store.pendingOutgoing[first.id])
            #expect(restored.createdAt == first.createdAt)
            #expect(restored.createdAt < (store.pendingOutgoing[second.id]?.createdAt ?? .distantPast))
        }
    }

    @Test("Entry 51 is rejected without eviction or sending")
    func capacity() async throws {
        try await withStore { store, dir in
            transport.responseHandler = { req in
                if req.url?.path == "/api/messages" { Issue.record("Sent past capacity") }
                return outboxJSONResponse(url: req.url!, body: #"{"success":true}"#)
            }
            for index in 0..<50 {
                let message = item(String(index), session: "other")
                store.pendingOutgoing[message.id] = message
            }
            store.persistPendingOutbox()
            store.composerText = "51"
            #expect(await store.sendCurrentDraft() == false)
            #expect(store.chatError != nil)
            #expect(store.composerText == "51")
            #expect(store.pendingOutgoing.count == 50)
            let saved = try HCMessageOutboxStore.load(in: dir)
            #expect(Set(saved.map(\.id)) == Set(store.pendingOutgoing.keys))
        }
    }

    @Test("Automatic replay leaves another conversation's recording active")
    func automaticVoice() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let directory = try makeTempDir()
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        transport.responseHandler = { request in
            if request.url?.path == "/api/groups" {
                return outboxJSONResponse(url: request.url!, body: #"{"groups":{"web:ios":{"name":"Home","folder":"main","is_my_home":true}},"sessions_by_group":{"web:ios":[{"id":"s1","name":"当前会话"}]}}"#)
            }
            return outboxJSONResponse(url: request.url!, body: #"{"success":true}"#)
        }
        let environment = AppEnvironment(
            keychain: OutboxTestCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
            stateCacheDirectory: directory, outboxDirectory: directory,
            isNetworkSatisfied: { true }, autoRestore: false, enableWebSocket: false,
            registerAsActive: false, wireSystemServices: false
        )
        let url = try #require(URL(string: "https://claw.example.com"))
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "outbox-test", transport: transport)
        try #require(try await environment.commitAuthenticatedSession(
            client: client, url: url, user: UserPublic(id: "u1", username: "alice"), token: "outbox-test"
        ))
        let account = try #require(environment.currentSession)
        let scene = environment.makeSceneSession()
        #expect(scene.accountSession === account)
        scene.voiceDictation.state = .recording
        account.store.pendingOutgoing["a"] = item("a", session: "other")
        await account.store.drainPendingOutbox()
        #expect(account.store.pendingOutgoing.isEmpty)
        #expect(scene.voiceDictation.state == .recording)
        await environment.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("A 401 on send retires credentials but preserves account-scoped outbox for replay after re-login")
    func unauthorizedSend() async throws {
        try await withStore { store, dir in
            let sentClientIds = LockedBox<[String]>([])
            let sentAttachmentCounts = LockedBox<[Int]>([])
            let rejectAuth = LockedBox(true)

            transport.responseHandler = { req in
                switch req.url?.path {
                case "/api/auth/login":
                    return outboxJSONResponse(
                        url: req.url!,
                        body: #"{"success":true,"session_token":"fresh.tok","user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#
                    )
                case "/api/groups":
                    return outboxJSONResponse(
                        url: req.url!,
                        body: #"{"groups":{"web:ios":{"name":"Home","folder":"main","is_my_home":true}},"sessions_by_group":{"web:ios":[{"id":"s1","name":"Main","isDefault":true}]}}"#
                    )
                case "/api/messages":
                    let json = try JSONDecoder().decode(HCJSON.self, from: readRequestBody(req))
                    sentClientIds.withLock { $0.append(json["clientMessageId"].string) }
                    sentAttachmentCounts.withLock { $0.append(json["attachments"].array.count) }
                    if rejectAuth.value {
                        return outboxJSONResponse(url: req.url!, status: 401, body: "{}")
                    }
                    return outboxJSONResponse(url: req.url!, body: #"{"success":true,"messageId":"m-reauth","disposition":"started"}"#)
                default:
                    return outboxJSONResponse(url: req.url!, body: "{}")
                }
            }

            let photo = OutgoingImageAttachment(data: "aA==")
            store.composerText = "keep after 401"
            store.composerAttachments = [photo]
            #expect(await store.sendCurrentDraft() == false)
            await store.identityCleanupTask?.value
            #expect(store.connectionState == .signedOut)
            #expect(store.keychain.load() == nil)
            #expect(store.pendingOutgoing.isEmpty)
            // Account-scoped outbox remains on disk (unlike explicit signOut).
            let preserved = try HCMessageOutboxStore.load(in: dir)
            #expect(preserved.count == 1)
            #expect(preserved.first?.persistedAttachmentRefs.count == 1)

            // Re-signing in as the same account restores and replays the exact original clientMessageId + photo.
            rejectAuth.value = false
            await store.signIn(serverURL: "https://outbox.example.com", username: "alice", password: "pw")
            await store.drainPendingOutbox(resetRetryBudget: true)

            #expect(store.pendingOutgoing.isEmpty)
            let ids = sentClientIds.value
            #expect(ids.count == 2)
            #expect(ids[0] == ids[1])
            #expect(sentAttachmentCounts.value == [1, 1])
        }
    }

    @Test("A second session can expire while the first request is pending")
    func expiresDuringDrain() async throws {
        try await withStore { store, _ in
            let first = item("first")
            let start = Date()
            let nearExpiry = item("second", created: start.addingTimeInterval(-86399), session: "s2")
            store.pendingOutgoing = [first.id: first, nearExpiry.id: nearExpiry]
            transport.responseHandler = { req in
                let text = try JSONDecoder().decode(HCJSON.self, from: readRequestBody(req))["content"].string
                #expect(text == "first")
                return outboxJSONResponse(url: req.url!, body: #"{"success":true}"#)
            }
            await store.drainPendingOutbox(now: {
                store.pendingOutgoing[first.id] == nil ? start.addingTimeInterval(2) : start
            })
            #expect(store.pendingOutgoing[nearExpiry.id]?.canAutoRetry == false)
        }
    }

    @Test("Recovered ACK in one SceneSession preserves newer drafts in another SceneSession")
    func multiWindowAck() async throws {
        let suite = "io.happyclaw.tests.outbox.multi.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let env = AppEnvironment(
            keychain: OutboxTestCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: dir,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let (_, session) = env.replaceSession(reason: .switchAccount, state: .live, serverURL: "https://claw.example", username: "alice")
        let store = session.store
        store.activateIdentity(serverURL: "https://claw.example", username: "alice")
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "u1", username: "alice"))
        store.connectionState = .connected(demo: false)

        let sceneA = env.makeSceneSession()
        let sceneB = env.makeSceneSession()
        #expect(sceneA !== sceneB)
        sceneA.selectedWorkspaceJid = "web:ios"; sceneA.selectedSessionId = "s1"
        sceneA.composerText = "sent"
        var message = item("sent")
        message.draftText = "sent"
        message.originWindow = sceneA.id.rawValue
        store.pendingOutgoing[message.id] = message

        sceneB.selectedWorkspaceJid = "web:ios"; sceneB.selectedSessionId = "other"
        sceneB.composerText = "new"
        let keyOther = try #require(sceneB.activeSessionKey)
        store.saveLocalDrafts()

        store.acknowledgePendingMessage(message.id)
        #expect(sceneA.composerText.isEmpty)
        #expect(sceneB.composerText == "new")
        #expect(AppStore.loadLocalDrafts(from: store.userDefaults)[store.draftKey(keyOther)]?.text == "new")
        #expect(store.draftsBySessionKey[store.draftKey(message.sessionKey)] == nil)
    }

    @Test("RFC-0003 P0-2: typing coalesces the local draft write; background flushes it")
    func draftWriteCoalesced() async throws {
        let suite = "io.happyclaw.tests.outbox.drafts.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defer { defaults.removePersistentDomain(forName: suite) }
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let env = AppEnvironment(
            keychain: OutboxTestCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport, stateCacheDirectory: dir, autoRestore: false, enableWebSocket: false,
            registerAsActive: false, wireSystemServices: false
        )
        let (_, session) = env.replaceSession(reason: .switchAccount, state: .live, serverURL: "https://claw.example", username: "alice")
        let store = session.store
        store.activateIdentity(serverURL: "https://claw.example", username: "alice")
        let scene = env.makeSceneSession()
        scene.selectedWorkspaceJid = "web:ios"; scene.selectedSessionId = "s1"
        let key = try #require(scene.activeSessionKey)
        for text in ["h", "he", "hel", "hello"] { scene.composerText = text }
        // In memory immediately, on disk not yet: no encode + defaults write per keystroke.
        #expect(store.draftsBySessionKey[store.draftKey(key)]?.text == "hello")
        #expect(AppStore.loadLocalDrafts(from: defaults)[store.draftKey(key)] == nil)
        #expect(store.localDraftWrite.hasPending)
        store.handleAppDidEnterBackground()
        #expect(!store.localDraftWrite.hasPending)
        #expect(AppStore.loadLocalDrafts(from: defaults)[store.draftKey(key)]?.text == "hello")
    }

    @Test("Edit recovers image-only and captioned quotes without duplicating attachments", arguments: ["", "caption"])
    func editAfterRestart(_ text: String) async throws {
        try await withStore { store, dir in
            let key = try #require(store.activeSessionKey)
            let quote = ChatMessage(id: "q", chatJid: key, sender: "a", senderName: "AI", content: "ref",
                                    timestamp: "2026-12-06T00:00:00Z", isFromMe: true)
            let photo = OutgoingImageAttachment(data: "aA==")
            let pending = PendingOutgoingMessage(id: "p", sessionKey: key, content: "quoted", attachments: [photo],
                                                 mode: .queue, timestamp: quote.timestamp, isSending: false,
                                                 quotedReply: quote, draftText: text)
            HCMessageOutboxStore.saveSync([pending], in: dir, ownerUserId: "u1")
            store.loadPersistedOutbox()
            store.composerText = text
            store.editPendingMessage(pending.id)
            #expect(store.composerText == text)
            #expect(store.composerAttachments == [photo])
            #expect(store.replyingToMessage?.id == quote.id)
            #expect(store.pendingOutgoing.isEmpty)
        }
    }

    @Test("Restored quoted photo and steer reuse the exact original body")
    func restoredRequest() async throws {
        try await withStore { store, _ in
            let key = try #require(store.activeSessionKey)
            let bodies = LockedBox<[HCJSON]>([])
            transport.responseHandler = { req in
                guard req.url?.path == "/api/messages" else {
                    return outboxJSONResponse(url: req.url!, body: #"{"messages":[],"items":[]}"#)
                }
                let json = try JSONDecoder().decode(HCJSON.self, from: readRequestBody(req))
                let count = bodies.withLock { $0.append(json); return $0.count }
                return outboxJSONResponse(url: req.url!, status: count == 1 ? 400 : 200, body: #"{"success":true}"#)
            }
            store.composerText = "caption"
            store.composerAttachments = [OutgoingImageAttachment(data: "aA==")]
            store.replyingToMessage = ChatMessage(id: "q", chatJid: key, sender: "a", senderName: "AI", content: "ref",
                                                 timestamp: "2026-12-06T00:00:00Z", isFromMe: true)
            #expect(await store.sendCurrentDraft(mode: .steer) == false)
            let nextEnv = AppEnvironment(
                keychain: store.keychain,
                userDefaults: store.userDefaults,
                cloudStore: InMemoryKeyValueCloudStore(),
                httpTransport: transport,
                stateCacheDirectory: store.stateCacheRootDirectory,
                autoRestore: false,
                enableWebSocket: false,
                registerAsActive: false,
                wireSystemServices: false
            )
            let (_, nextSession) = nextEnv.replaceSession(reason: .switchAccount, state: .live, serverURL: store.serverURLString, username: "alice")
            let next = nextSession.store
            next.activateIdentity(serverURL: store.serverURLString, username: "alice")
            next.reconcileAuthenticatedAccountUser(UserPublic(id: "u1", username: "alice"))
            next.apiClient = store.apiClient
            next.connectionState = .connected(demo: false)
            let scene = nextEnv.makeSceneSession()
            await scene.selectSession(workspaceJid: "web:ios", sessionId: "s1")
            #expect(scene.composerText.isEmpty)
            #expect(scene.composerAttachments.isEmpty)
            #expect(scene.replyingToMessage == nil)
            let restored = try #require(next.pendingOutgoing.values.first)
            #expect(restored.quotedReply?.id == "q")
            #expect(restored.attachments.count == 1)
            await scene.retryPendingMessage(restored.id)
            let sent = bodies.value
            #expect(sent.count == 2)
            #expect(sent.first == sent.last)
            #expect(next.pendingOutgoing.isEmpty)
        }
    }

    @Test("SceneSessions independently reflect sending state for their respective active sessions")
    func sceneSendingState() async throws {
        let suite = "io.happyclaw.tests.outbox.sending.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defer { defaults.removePersistentDomain(forName: suite) }

        let env = AppEnvironment(
            keychain: OutboxTestCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let (_, session) = env.replaceSession(reason: .switchAccount, state: .live, serverURL: "https://claw.example", username: "alice")
        let sceneA = env.makeSceneSession()
        let sceneB = env.makeSceneSession()
        #expect(sceneA !== sceneB)

        await sceneA.selectSession(workspaceJid: "web:ios", sessionId: "s1", loadContent: false)
        await sceneB.selectSession(workspaceJid: "web:ios", sessionId: "s2", loadContent: false)
        let keyA = try #require(sceneA.activeSessionKey)

        session.store.sendingSessionKeys.insert(keyA)
        #expect(sceneA.isSending)
        #expect(!sceneB.isSending)
        session.store.sendingSessionKeys.remove(keyA)
        #expect(!sceneA.isSending)
        #expect(!sceneB.isSending)
    }

    @Test("Late echo and discard advance only their own queue", arguments: [true, false])
    func advanceQueue(_ echo: Bool) async throws {
        try await withStore(delays: [.seconds(60)]) { store, _ in
            let sent = LockedBox<[String]>([])
            transport.responseHandler = { req in
                guard req.url?.path == "/api/messages" else { return outboxJSONResponse(url: req.url!, body: "{}") }
                let text = try JSONDecoder().decode(HCJSON.self, from: readRequestBody(req))["content"].string
                sent.withLock { $0.append(text) }
                return outboxJSONResponse(url: req.url!, status: text == "B" ? 200 : 503, body: #"{"success":true}"#)
            }
            await store.sendCurrentDraft(overrideText: "A")
            let head = try #require(store.pendingOutgoing.values.first)
            await store.sendCurrentDraft(overrideText: "B")
            store.selectedSessionId = "s2"
            await store.sendCurrentDraft(overrideText: "C")
            if echo {
                store.reconcilePendingEcho(ChatMessage(id: "srv", chatJid: head.sessionKey, sender: "alice",
                    senderName: "Alice", content: "A", timestamp: head.timestamp, isFromMe: false, clientMessageId: head.id))
            } else {
                store.discardPendingMessage(head.id)
            }
            for _ in 0..<50 {
                if store.pendingOutgoing.count == 1 { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            for task in store.sharedData.outboxDrainTasks.values { await task.value }
            #expect(sent.value == ["A", "C", "B"])
            #expect(store.pendingOutgoing.values.map(\.content) == ["C"])
            #expect(store.sharedData.outboxRetryTasks[head.sessionKey] == nil)
        }
    }

    @Test("Permanently missing attachment quarantines only the broken entry so healthy items and new sends proceed")
    func missingAttachmentQuarantinesBrokenEntryOnly() async throws {
        try await withStore { store, dir in
            let photo = OutgoingImageAttachment(data: "aA==")
            let broken = PendingOutgoingMessage(id: "broken-1", sessionKey: "web:ios#agent:s1", content: "missing photo",
                attachments: [photo], mode: .queue, timestamp: "2026-12-06T00:00:00Z", isSending: false)
            let healthy = PendingOutgoingMessage(id: "healthy-1", sessionKey: "web:ios#agent:s2", content: "still ok",
                attachments: [], mode: .queue, timestamp: "2026-12-06T00:01:00Z", isSending: false)
            HCMessageOutboxStore.saveSync([broken, healthy], in: dir, ownerUserId: "u1")

            // Permanently delete the attachment directory so `broken-1` cannot be recovered.
            try FileManager.default.removeItem(at: dir.appendingPathComponent("attachments"))

            store.loadPersistedOutbox()
            #expect(!store.hasUnrecoverableOutboxError)
            #expect(store.pendingOutgoing["broken-1"] == nil)
            #expect(store.pendingOutgoing["healthy-1"]?.content == "still ok")
            let files = try FileManager.default.contentsOfDirectory(atPath: dir.path)
            #expect(files.contains { $0.hasPrefix("outbox.corrupt-") && $0.hasSuffix(".json") })

            // Sending new messages still works without deadlock.
            transport.responseHandler = { req in
                outboxJSONResponse(url: req.url!, body: #"{"success":true,"messageId":"m-new","disposition":"started"}"#)
            }
            store.composerText = "brand new message"
            #expect(await store.sendCurrentDraft())
        }
    }

    @Test("Unknown manifest version is quarantined while keeping attachments intact and allowing new sends")
    func unknownManifestVersionQuarantined() async throws {
        try await withStore { store, dir in
            let attachmentsDir = dir.appendingPathComponent("attachments", isDirectory: true)
            try FileManager.default.createDirectory(at: attachmentsDir, withIntermediateDirectories: true)
            let futureAttachment = attachmentsDir.appendingPathComponent("future_att.b64")
            try Data("ZnV0dXJl".utf8).write(to: futureAttachment)
            let futureManifest = #"{"version":99,"items":[]}"#
            try Data(futureManifest.utf8).write(to: dir.appendingPathComponent("outbox.json"))

            store.loadPersistedOutbox()
            #expect(!store.hasUnrecoverableOutboxError)
            #expect(store.pendingOutgoing.isEmpty)
            #expect(!FileManager.default.fileExists(atPath: dir.path))
            let siblings = try FileManager.default.contentsOfDirectory(
                at: dir.deletingLastPathComponent(), includingPropertiesForKeys: nil
            )
            let quarantined = try #require(siblings.first {
                $0.lastPathComponent.hasPrefix(dir.lastPathComponent + ".quarantine-")
            })
            #expect(try String(contentsOf: quarantined.appendingPathComponent("outbox.json"), encoding: .utf8) == futureManifest)
            let quarantinedAttachment = quarantined.appendingPathComponent("attachments/future_att.b64")
            // Keep attachments intact for potential recovery after temporary downgrade, even after new sends.
            #expect(FileManager.default.fileExists(atPath: quarantinedAttachment.path))

            transport.responseHandler = { req in
                outboxJSONResponse(url: req.url!, body: #"{"success":true,"messageId":"m-v99","disposition":"started"}"#)
            }
            store.composerText = "after downgrade"
            #expect(await store.sendCurrentDraft())
            #expect(try String(contentsOf: quarantinedAttachment, encoding: .utf8) == "ZnV0dXJl")
        }
    }

    @Test("Staged attachments survive concurrent ACK empty-manifest wipe and orphan GC before manifest commit")
    func stagedAttachmentsSurviveConcurrentAckAndOrphanGC() async throws {
        try await withStore { store, dir in
            let key = try #require(store.activeSessionKey)
            let photoA = OutgoingImageAttachment(id: "att-a", data: "QUFB")
            let photoB = OutgoingImageAttachment(id: "att-b", data: "QkJC")
            let msgA = PendingOutgoingMessage(
                id: "msg-a",
                sessionKey: key,
                content: "A",
                attachments: [photoA],
                mode: .queue,
                timestamp: "2026-12-06T00:00:00Z",
                isSending: true
            )
            store.pendingOutgoing[msgA.id] = msgA
            #expect(store.persistPendingOutbox())

            // Message B finishes staging its attachment while suspended before inserting into pendingOutgoing.
            let refsB = try await HCMessageOutboxStore.stageAttachments(for: "msg-b", attachments: [photoB], in: dir)
            defer { HCMessageOutboxStore.releaseStagedAttachments(refsB, in: dir) }
            let fileB = dir.appendingPathComponent("attachments").appendingPathComponent(refsB[0].fileKey)
            #expect(FileManager.default.fileExists(atPath: fileB.path))

            // 1. Concurrent ACK empties pendingOutgoing and triggers writeManifestSync([]).
            store.acknowledgePendingMessage(msgA.id)
            #expect(store.pendingOutgoing.isEmpty)
            #expect(FileManager.default.fileExists(atPath: fileB.path))

            // 2. Another message C persists (triggering pruneOrphanAttachments with non-empty manifest).
            let msgC = PendingOutgoingMessage(
                id: "msg-c",
                sessionKey: "web:ios#agent:s2",
                content: "C",
                attachments: [],
                mode: .queue,
                timestamp: "2026-12-06T00:00:01Z",
                isSending: false
            )
            store.pendingOutgoing[msgC.id] = msgC
            #expect(store.persistPendingOutbox())
            #expect(FileManager.default.fileExists(atPath: fileB.path))

            // 3. Message B resumes, commits manifest with lazy refs only, and delivers its photo cleanly.
            let msgB = PendingOutgoingMessage(
                id: "msg-b",
                sessionKey: key,
                content: "B",
                attachments: [],
                persistedAttachmentRefs: refsB,
                mode: .queue,
                timestamp: "2026-12-06T00:00:02Z",
                isSending: false
            )
            store.pendingOutgoing[msgB.id] = msgB
            #expect(store.persistPendingOutbox())
            HCMessageOutboxStore.releaseStagedAttachments(refsB, in: dir)

            let sentPhotoData = LockedBox<[String]>([])
            transport.responseHandler = { req in
                if req.url?.path == "/api/attachments/upload" {
                    return outboxJSONResponse(url: req.url!, status: 404, body: "{}")
                }
                let json = try JSONDecoder().decode(HCJSON.self, from: readRequestBody(req))
                for att in json["attachments"].array {
                    sentPhotoData.withLock { $0.append(att["data"].string) }
                }
                return outboxJSONResponse(url: req.url!, body: #"{"success":true,"messageId":"m-ok","disposition":"started"}"#)
            }

            await store.drainPendingOutbox(forSessionKey: key, resetRetryBudget: true)
            #expect(store.pendingOutgoing[msgB.id] == nil)
            #expect(sentPhotoData.value == ["QkJC"])
            // After B is confirmed and C has no attachments, attachments/ directory is cleaned up.
            #expect(!FileManager.default.fileExists(atPath: fileB.path))
        }
    }

    @Test("Unreadable outbox filesystem error provides a recovery escape hatch via discardUnrecoverableOutbox")
    func unreadableManifestEscapeHatch() async throws {
        try await withStore { store, dir in
            // Make outbox.json a directory so reading it throws an OS I/O error rather than decode error.
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("outbox.json"), withIntermediateDirectories: true)

            store.loadPersistedOutbox()
            #expect(store.hasUnrecoverableOutboxError)
            store.composerText = "blocked while unreadable"
            #expect(await store.sendCurrentDraft() == false)

            // User triggers the UI escape hatch to discard the unreadable outbox and resume sending.
            store.discardUnrecoverableOutbox()
            #expect(!store.hasUnrecoverableOutboxError)

            transport.responseHandler = { req in
                outboxJSONResponse(url: req.url!, body: #"{"success":true,"messageId":"m-recovered","disposition":"started"}"#)
            }
            #expect(await store.sendCurrentDraft())
        }
    }

    @Test("Queued item behind a non-retryable failed head reports blocked state; unified clock governs failure expiry")
    func blockedHeadStateAndUnifiedClock() async throws {
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let currentClock = LockedBox(base)

        try await withStore(delays: [.seconds(60)], now: { currentClock.value }) { store, _ in
            let key = try #require(store.activeSessionKey)
            let head = PendingOutgoingMessage(
                id: "head-1",
                sessionKey: key,
                content: "head-bad",
                attachments: [],
                mode: .queue,
                timestamp: "2026-12-06T00:00:00Z",
                createdAt: base,
                isSending: false
            )
            store.pendingOutgoing[head.id] = head
            store.persistPendingOutbox()

            // First fail head with a timeout while clock advances past 24h during the in-flight request.
            transport.responseHandler = { _ in
                currentClock.value = base.addingTimeInterval(HCMessageOutboxStore.serverDedupWindow + 10)
                throw URLError(.timedOut)
            }
            await store.drainPendingOutbox(resetRetryBudget: true)

            // Unified clock inside deliverPendingMessage catch marks head expired (canAutoRetry == false).
            let failedHead = try #require(store.pendingOutgoing[head.id])
            #expect(!failedHead.canAutoRetry)
            #expect(!failedHead.isWaitingAutoRetry)

            // Queue a second message behind the failed head -> must report blocked by failed head.
            store.composerText = "queued behind expired head"
            #expect(await store.sendCurrentDraft() == false)
            let second = try #require(store.pendingOutgoing.values.first { $0.id != head.id })
            #expect(store.isPendingBlockedByFailedHead(second))
            #expect(!store.isPendingBlockedByFailedHead(failedHead))
        }
    }

    @Test("A reset pauses replay durably before the server can clear history")
    func resetWhilePending() async throws {
        try await withStore { store, dir in
            let pending = item("before-reset")
            store.pendingOutgoing[pending.id] = pending
            store.persistPendingOutbox()
            transport.responseHandler = { req in
                let snapshot = try HCMessageOutboxStore.load(in: dir)
                #expect(snapshot.first?.canAutoRetry == false)
                return outboxJSONResponse(url: req.url!, body: #"{"success":true}"#)
            }
            await store.clearActiveHistory()
            #expect(store.pendingOutgoing.isEmpty)
            let saved = try HCMessageOutboxStore.load(in: dir)
            #expect(saved.isEmpty)
        }
    }

    @Test("An automatic replay returns to the outbox after a timeout for a new deadline check")
    func retryDeadline() async throws {
        try await withStore { store, _ in
            let pending = item("deadline")
            store.pendingOutgoing[pending.id] = pending
            let attempts = LockedBox(0)
            transport.responseHandler = { req in
                if req.url?.path == "/api/messages" { attempts.withLock { $0 += 1 } }
                throw URLError(.timedOut)
            }
            await store.drainPendingOutbox()
            #expect(attempts.value == 1)
        }
    }

    @Test("Structured server error codes drive outbox guidance and Retry-After scheduling (R0-4.10)")
    func structuredErrorCodesAndRetryAfterGuidance() async throws {
        // Direct mapping checks for documented HappyClawErrorCode values.
        let sessionRequiredErr = HappyClawAPIError.serverError(
            status: 400,
            message: "sessionId is required",
            code: HappyClawErrorCode.sessionRequired.rawValue
        )
        #expect(HCMessageOutboxStore.failureMessage(for: sessionRequiredErr).contains("会话"))

        let dedupErr = HappyClawAPIError.serverError(
            status: 409,
            message: "clientMessageId already used",
            code: HappyClawErrorCode.dedupConflict.rawValue
        )
        #expect(HCMessageOutboxStore.failureMessage(for: dedupErr).contains("冲突"))

        let throttledWithWait = HappyClawAPIError.serverError(
            status: 429,
            message: "Too many requests",
            code: HappyClawErrorCode.tooManyAttempts.rawValue,
            retryAfter: 12.2
        )
        #expect(HCMessageOutboxStore.failureMessage(for: throttledWithWait).contains("13 秒"))

        let throttledClamped = HappyClawAPIError.serverError(
            status: 429,
            message: "Too many requests",
            code: HappyClawErrorCode.tooManyAttempts.rawValue,
            retryAfter: 900
        )
        #expect(HCMessageOutboxStore.failureMessage(for: throttledClamped).contains("300 秒"))

        let throttledNoWait = HappyClawAPIError.serverError(
            status: 429,
            message: "Too many requests",
            code: HappyClawErrorCode.tooManyAttempts.rawValue
        )
        #expect(HCMessageOutboxStore.failureMessage(for: throttledNoWait).contains("频繁"))

        let unknownCodeErr = HappyClawAPIError.serverError(
            status: 400,
            message: "custom server message",
            code: "UNLISTED_CODE"
        )
        #expect(HCMessageOutboxStore.failureMessage(for: unknownCodeErr) == "custom server message")

        // 1a. Real server main 409 dedup conflict (src/web.ts DEDUP_CONFLICT: status-only { error }, no `code`):
        //     permanent failure (no auto-retry) with clear conflict guidance.
        try await withStore(delays: [.seconds(2)]) { store, _ in
            transport.responseHandler = { req in
                guard req.url?.path == "/api/messages" else {
                    return outboxJSONResponse(url: req.url!, body: "{}")
                }
                return outboxJSONResponse(
                    url: req.url!,
                    status: 409,
                    body: #"{"error":"clientMessageId was already used for a different message"}"#
                )
            }
            store.composerText = "duplicate payload real server"
            #expect(await store.sendCurrentDraft() == false)
            let pending = try #require(store.pendingOutgoing.values.first)
            #expect(pending.canAutoRetry == false)
            #expect(pending.isWaitingAutoRetry == false)
            #expect(pending.error == "该消息编号已与另一条内容冲突，请重新编辑后发送。")
        }

        // 1b. Forward-looking 409 DEDUP_CONFLICT code: also permanent with structured guidance.
        try await withStore(delays: [.seconds(2)]) { store, _ in
            transport.responseHandler = { req in
                guard req.url?.path == "/api/messages" else {
                    return outboxJSONResponse(url: req.url!, body: "{}")
                }
                return outboxJSONResponse(
                    url: req.url!,
                    status: 409,
                    body: #"{"error":"clientMessageId already used for a different payload","code":"DEDUP_CONFLICT"}"#
                )
            }
            store.composerText = "duplicate payload coded"
            #expect(await store.sendCurrentDraft() == false)
            let pending = try #require(store.pendingOutgoing.values.first)
            #expect(pending.canAutoRetry == false)
            #expect(pending.isWaitingAutoRetry == false)
            #expect(pending.error == HCMessageOutboxStore.failureMessage(for: dedupErr))
        }

        // 2. Real server 400 session_required: permanent failure with structured session guidance.
        try await withStore(delays: [.seconds(2)]) { store, _ in
            transport.responseHandler = { req in
                guard req.url?.path == "/api/messages" else {
                    return outboxJSONResponse(url: req.url!, body: "{}")
                }
                return outboxJSONResponse(
                    url: req.url!,
                    status: 400,
                    body: #"{"error":"sessionId is required for workspace messages","code":"session_required"}"#
                )
            }
            store.composerText = "missing session"
            #expect(await store.sendCurrentDraft() == false)
            let pending = try #require(store.pendingOutgoing.values.first)
            #expect(pending.canAutoRetry == false)
            #expect(pending.isWaitingAutoRetry == false)
            #expect(pending.error == HCMessageOutboxStore.failureMessage(for: sessionRequiredErr))
        }

        // 3. 429 TOO_MANY_ATTEMPTS with real server `retry_after_seconds` body field (even without Retry-After header):
        //    retryable, surfaces wait seconds, and schedules backoff task.
        try await withStore(delays: [.seconds(2)]) { store, _ in
            let key = try #require(store.activeSessionKey)
            transport.responseHandler = { req in
                guard req.url?.path == "/api/messages" else {
                    return outboxJSONResponse(url: req.url!, body: "{}")
                }
                return outboxJSONResponse(
                    url: req.url!,
                    status: 429,
                    body: #"{"error":"Too many attempts. Try again in 45s","code":"TOO_MANY_ATTEMPTS","retry_after_seconds":45}"#
                )
            }
            store.composerText = "rate limited"
            #expect(await store.sendCurrentDraft() == false)
            let pending = try #require(store.pendingOutgoing.values.first)
            #expect(pending.canAutoRetry == true)
            #expect(pending.isWaitingAutoRetry == true)
            #expect(pending.error?.contains("45 秒") == true)
            #expect(store.sharedData.outboxRetryTasks[key] != nil)
        }
    }
}
