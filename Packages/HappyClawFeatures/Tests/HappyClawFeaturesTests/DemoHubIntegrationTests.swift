import Foundation
import HappyClawCore
import HappyClawDemo
import HappyClawDemoTesting
@testable import HappyClawFeatures
import HappyClawKit
import Testing
import HappyClawSession

private final class DemoIntegrationCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerCredentials?

    init(_ initial: ServerCredentials? = nil) {
        self.stored = initial
    }

    func save(_ credentials: ServerCredentials) throws { lock.withLock { stored = credentials } }
    func load() -> ServerCredentials? { lock.withLock { stored } }
    func clear() { lock.withLock { stored = nil } }
}

private final class CountingCloudStore: KeyValueCloudStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private var _writeCount = 0
    private var _syncCount = 0

    var isAvailable: Bool { true }
    var writeCount: Int { lock.withLock { _writeCount } }
    var syncCount: Int { lock.withLock { _syncCount } }

    func data(forKey key: String) -> Data? {
        lock.withLock { storage[key] }
    }

    func set(_ data: Data?, forKey key: String) {
        lock.withLock {
            _writeCount += 1
            if let data { storage[key] = data } else { storage.removeValue(forKey: key) }
        }
    }

    @discardableResult
    func synchronize() -> Bool {
        lock.withLock {
            _syncCount += 1
            return true
        }
    }
}

@Suite("DemoHub & Transport Injection Integration", .timeLimit(.minutes(1)))
@MainActor
struct DemoHubIntegrationTests {
    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suite = "io.happyclaw.demo.integration.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        return (defaults, suite)
    }

    private func waitYielding(maxSeconds: Double = 5, until condition: @MainActor () -> Bool) async -> Bool {
        await waitYielding(until: ContinuousClock.now + .seconds(maxSeconds), condition)
    }

    /// Yields until `condition` holds or `deadline` passes; stops early when the test is cancelled
    /// (its time limit). A test with several waits shares one deadline, so a slow machine spends the
    /// test's whole budget where it is needed instead of failing one fixed 5 s wait.
    private func waitYielding(until deadline: ContinuousClock.Instant, _ condition: @MainActor () async -> Bool) async -> Bool {
        while ContinuousClock.now < deadline, !Task.isCancelled {
            if await condition() { return true }
            await Task.yield()
        }
        return await condition()
    }

    @Test("signInDemo exercises real HTTPTransport and EventTransport end-to-end through DemoHub")
    func signInDemoExercisesFullHTTPAndEventTransports() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let savedCreds = ServerCredentials(serverURL: "https://prod.example.com", username: "real-user", sessionToken: "real.tok")
        let keychain = DemoIntegrationCredentialStore(savedCreds)
        let outboxDir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-demo-int-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: outboxDir)
        }

        let hub = DemoHub(configuration: DemoHub.Configuration(replyStepDelayMs: 0, recordsRequests: true))
        let store = AppStore(
            keychain: keychain,
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            outboxDirectory: outboxDir,
            autoRestore: false,
            enableWebSocket: true
        )

        await store.signInDemo(hub: hub)
        #expect(store.connectionState == .connected(demo: true))
        #expect(store.currentUser?.username == "demo")
        #expect(hub.recordedRequests.contains { $0.httpMethod == "GET" && $0.url?.path == "/api/auth/me" })
        #expect(hub.recordedRequests.contains { $0.httpMethod == "GET" && $0.url?.path == "/api/groups" })

        // Wait for the simulated WebSocket connection to register before sending so streamed frames arrive.
        // Same in-process socket as the live-resume test: one budget for both waits, inside the time limit.
        let deadline = ContinuousClock.now + .seconds(45)
        #expect(await waitYielding(until: deadline) { hub.activeWebSocketConnectionCount >= 1 })

        let prompt = "验证 DemoHub 端到端链路"
        store.composerText = prompt
        let sent = await store.sendCurrentDraft()
        #expect(sent == true)
        #expect(hub.recordedRequests.contains { $0.httpMethod == "POST" && $0.url?.path == "/api/messages" })

        // Scripted reply streams through EventTransport -> HappyClawWebSocketClient -> AppStore.
        let gotReply = await waitYielding(until: deadline) {
            store.activeMessages.contains { $0.isFromMe && $0.content.contains(prompt) }
        }
        #expect(gotReply == true)

        // Model effort switch routes through PUT /api/groups/:jid/model-selection.
        #expect(await store.selectEffort("max") == true)
        #expect(store.activeModelSelection?.effectiveEffort == "max")
        #expect(hub.recordedRequests.contains { $0.httpMethod == "PUT" && ($0.url?.path.hasSuffix("/model-selection") ?? false) })

        // File read succeeds through DemoHub; file write returns 403 read-only error.
        let client = try #require(store.apiClient)
        let wsJid = try #require(store.selectedWorkspaceJid)
        let doc = try await client.fetchFileContent(workspaceJid: wsJid, sessionId: store.selectedSessionId, path: "ARCHITECTURE.md")
        #expect(!doc.content.isEmpty)

        do {
            try await client.saveFileContent(workspaceJid: wsJid, sessionId: store.selectedSessionId, path: "ARCHITECTURE.md", content: "mutated")
            Issue.record("DemoHub must reject workspace file writes with HTTP 403")
        } catch let error as HappyClawAPIError {
            #expect(error.statusCode == 403)
        }

        // Signing out of Demo resets state while leaving real Keychain credentials intact.
        await store.signOut()
        #expect(store.connectionState == .signedOut)
        #expect(keychain.load() == savedCreds)
    }

    @Test("Demo live-resume reconciles offline reply through AppResumeController and EventTransport")
    func demoLiveResumeReconcilesOfflineReplyViaEventTransport() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let hub = DemoHub(configuration: DemoHub.Configuration(replyStepDelayMs: 0, simulateLiveResume: true))
        let store = AppStore(
            keychain: DemoIntegrationCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: true
        )
        store.enterDemoMode(hub: hub)
        // One budget for every wait below, inside the suite's 1-minute limit: under a loaded full run
        // the in-process socket took longer than the old fixed 5 s to connect (2026-12-14).
        let deadline = ContinuousClock.now + .seconds(45)
        #expect(await waitYielding(until: deadline) { hub.activeWebSocketConnectionCount >= 1 })
        let ws = try #require(store.wsClient)
        try #require(await waitYielding(until: deadline) { await ws.currentResumeSequence > 0 })

        // Socket actor 可能已记录游标，而 MainActor 尚未处理首次连接的事件。
        // 先完成冷启动同步，后台往返的断言只计算这一次恢复带来的增量。
        try #require(await waitYielding(until: deadline) { store.resume.resyncCount >= 1 })
        let initialSync = try #require(store.resume.resyncTask)
        await initialSync.value

        // 负载下可能多一次重连带来额外同步：只看这次后台往返之后的增量。
        let beforeCount = store.resume.resyncCount
        await store.simulateBackgroundTrip()

        let reconciled = await waitYielding(until: deadline) {
            store.resume.resyncCount >= beforeCount + 1
                && store.activeMessages.contains { $0.content == "离开期间的回复 1" }
        }
        #expect(reconciled, """
        后台恢复：期待重同步次数 \(beforeCount + 1)，实际 \(store.resume.resyncCount)；
        离线回复已到达=\(store.activeMessages.contains { $0.content == "离开期间的回复 1" })，
        WebSocket 已连接=\(store.wsConnected)，等待 resume ack=\(store.resume.awaitingResumeAck)。
        """)
        await store.signOut()
    }

    @Test("FakeHub injects isolated HTTPTransport and EventTransport into AppStore without global stubs")
    func fakeHubRoutesLiveAppStoreCallsWithoutGlobalState() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let outboxDir = FileManager.default.temporaryDirectory.appendingPathComponent("hc-fakehub-int-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: outboxDir)
        }

        let fakeHub = FakeHub { request in
            FakeHub.response(for: request, status: 200, json: "{}")
        }
        fakeHub
            .register("POST", "/api/auth/login", json: #"{"success":true,"session_token":"fake.tok","user":{"id":"u-fake","username":"alice","role":"admin","status":"active"}}"#)
            .register("GET", "/api/groups", json: #"{"groups":{"web:fake":{"name":"Fake WS","folder":"fake","is_my_home":true}},"sessions_by_group":{"web:fake":[{"id":"s1","name":"Main","isDefault":true}]}}"#)
            .register("GET", "/api/groups/web:fake/messages", json: #"{"messages":[],"hasMore":false}"#)
            .register("GET", "/api/follow-ups", json: #"{"items":[]}"#)
            .register("POST", "/api/messages", json: #"{"success":true,"messageId":"m-fake-1","timestamp":"2026-12-08T12:00:00Z","disposition":"started","runId":"r-fake-1"}"#)

        let store = AppStore(
            keychain: DemoIntegrationCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: fakeHub,
            eventTransport: fakeHub,
            outboxDirectory: outboxDir,
            autoRestore: false,
            enableWebSocket: false
        )

        await store.signIn(serverURL: "https://fake.example.com", username: "alice", password: "Password123!")
        #expect(store.connectionState == .connected(demo: false))
        #expect(store.workspaces.map(\.jid) == ["web:fake"])

        store.composerText = "通过 FakeHub 发送"
        #expect(await store.sendCurrentDraft() == true)
        #expect(store.activeMessages.contains { $0.id == "m-fake-1" && $0.content == "通过 FakeHub 发送" })
        #expect(fakeHub.requestCount(method: "POST", path: "/api/auth/login") == 1)
        #expect(fakeHub.requestCount(method: "GET", path: "/api/groups") == 1)
        #expect(fakeHub.requestCount(method: "POST", path: "/api/messages") == 1)
    }

    @Test("Ephemeral Demo session never writes to iCloud KVS, disk cache, outbox, UserDefaults drafts, or APNs, and preserves real account outbox")
    func demoSessionIsolatesPersistenceAndPreservesRealAccountOutbox() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent("hc-demo-iso-cache-\(UUID().uuidString)", isDirectory: true)
        let outboxRoot = FileManager.default.temporaryDirectory.appendingPathComponent("hc-demo-iso-outbox-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheRoot)
            try? FileManager.default.removeItem(at: outboxRoot)
        }

        let realCreds = ServerCredentials(serverURL: "https://prod.example.com", username: "alice", sessionToken: "real.tok")
        let keychain = DemoIntegrationCredentialStore(realCreds)
        let cloudStore = CountingCloudStore()

        let realTransport = FakeHub { request in
            FakeHub.response(for: request, status: 200, json: #"{"success":true}"#)
        }
        let store = AppStore(
            keychain: keychain,
            userDefaults: defaults,
            cloudStore: cloudStore,
            httpTransport: realTransport,
            stateCacheDirectory: cacheRoot,
            outboxDirectory: outboxRoot,
            autoRestore: false,
            enableWebSocket: false,
            enableMessageDiskCache: true
        )
        store.sharedData.preferences.iCloudSyncEnabled = true

        // Seed a real signed-in account with an unsent durable outbox message on disk.
        store.serverURLString = realCreds.serverURL
        store.activateIdentity(serverURL: realCreds.serverURL, username: realCreds.username)
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "u-alice", username: "alice"))
        store.connectionState = .connected(demo: false)
        let realOutboxDir = try #require(store.outboxDirectory)
        let realPending = PendingOutgoingMessage(
            id: "real-unsent-1",
            sessionKey: "web:home#agent:s1",
            content: "真实账号尚未发出的消息",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-08T10:00:00Z",
            isSending: false
        )
        store.pendingOutgoing = [realPending.id: realPending]
        #expect(store.persistPendingOutbox() == true)
        #expect(try HCMessageOutboxStore.load(in: realOutboxDir).map(\.id) == ["real-unsent-1"])

        // Clear any cache directory created before Demo so we strictly detect any Demo disk cache writes.
        HCStateCache.flush()
        try? FileManager.default.removeItem(at: cacheRoot)

        let cloudWritesBeforeDemo = cloudStore.writeCount
        let cloudSyncsBeforeDemo = cloudStore.syncCount
        let draftsBeforeDemo = AppStore.loadLocalDrafts(from: defaults)

        // Enter Demo while signed in as a real user -> real unsent outbox MUST survive on disk.
        let hub = DemoHub(configuration: DemoHub.Configuration(replyStepDelayMs: 0, recordsRequests: true))
        store.enterDemoMode(hub: hub)
        #expect(store.persistsSessionState == false)
        #expect(store.outboxDirectory == nil)
        #expect(store.stateCacheDirectory == nil)
        #expect(try HCMessageOutboxStore.load(in: realOutboxDir).map(\.id) == ["real-unsent-1"])

        // Exercise every mutation path that triggers persistence/sync on real accounts:
        // pin session, read anchor, edit draft, send message, refresh workspaces, sync cloud, register APNs.
        let wsJid = try #require(store.selectedWorkspaceJid)
        let demoKey = try #require(store.activeSessionKey)
        let anchorMsgId = try #require(store.activeMessages.first?.id)
        store.rememberReadAnchor(anchorMsgId, for: demoKey)
        #expect(store.lastReadAnchorBySessionKey[demoKey]?.messageId == anchorMsgId)
        let demoReadAnchorsKey = store.readAnchorsDefaultsKey

        if let targetSession = store.sessionsByWorkspace[wsJid]?.first(where: { !$0.isPinned }) {
            await store.togglePinSession(workspaceJid: wsJid, session: targetSession)
        }
        store.composerText = "不应该落盘的演示草稿"
        store.scheduleDebouncedDraftPersistence()
        store.pushCloudSnapshotIfEnabled()
        store.syncWithCloudNow(showFeedback: false)

        store.composerText = "验证演示发送不写磁盘缓存和 outbox"
        #expect(await store.sendCurrentDraft() == true)
        await store.refreshWorkspaces()
        await store.syncAPNsTokenToServer("deadbeef00112233445566778899aabb")
        store.flushPendingMessageCachePersists()
        HCStateCache.flush()

        // 1. iCloud KVS had zero writes and zero syncs during Demo.
        #expect(cloudStore.writeCount == cloudWritesBeforeDemo)
        #expect(cloudStore.syncCount == cloudSyncsBeforeDemo)

        // 2. Local drafts and read anchors in UserDefaults were not polluted by Demo.
        #expect(AppStore.loadLocalDrafts(from: defaults) == draftsBeforeDemo)
        #expect(defaults.data(forKey: demoReadAnchorsKey) == nil)

        // 3. State & message disk cache directory was never written to during Demo.
        let cacheEntries = (try? FileManager.default.contentsOfDirectory(atPath: cacheRoot.path)) ?? []
        #expect(cacheEntries.isEmpty)

        // 4. Outbox directory contains ONLY the real account's namespace and preserved unsent item.
        let outboxNamespaces = try FileManager.default.contentsOfDirectory(atPath: outboxRoot.path)
        #expect(outboxNamespaces == [realOutboxDir.lastPathComponent])
        #expect(try HCMessageOutboxStore.load(in: realOutboxDir).map(\.id) == ["real-unsent-1"])

        // 5. Real APNs device token was never sent to DemoHub (neither register nor unregister).
        await store.signOut()
        await store.identityCleanupTask?.value
        let apnsRequests = hub.recordedRequests.filter { ($0.url?.path ?? "").contains("apns") }
        #expect(apnsRequests.isEmpty)

        // 6. Real account's unsent outbox STILL survives after signing out of Demo.
        #expect(try HCMessageOutboxStore.load(in: realOutboxDir).map(\.id) == ["real-unsent-1"])
    }
}
