import Foundation
import HappyClawCore
import HappyClawDemo
@testable import HappyClawFeatures
import HappyClawKit
import Testing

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

@Suite("DemoHub & Transport Injection Integration")
@MainActor
struct DemoHubIntegrationTests {
    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suite = "io.happyclaw.demo.integration.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        return (defaults, suite)
    }

    private func waitYielding(maxSeconds: Double = 5, until condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(maxSeconds)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            await Task.yield()
        }
        return condition()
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

        let hub = DemoHub(configuration: DemoHub.Configuration(replyStepDelayMs: 0))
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
        #expect(await waitYielding { hub.activeWebSocketConnectionCount >= 1 })

        let prompt = "验证 DemoHub 端到端链路"
        store.composerText = prompt
        let sent = await store.sendCurrentDraft()
        #expect(sent == true)
        #expect(hub.recordedRequests.contains { $0.httpMethod == "POST" && $0.url?.path == "/api/messages" })

        // Scripted reply streams through EventTransport -> HappyClawWebSocketClient -> AppStore.
        let gotReply = await waitYielding {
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
        #expect(await waitYielding { hub.activeWebSocketConnectionCount >= 1 })

        let beforeCount = store.resume.resyncCount
        await store.simulateBackgroundTrip()

        let reconciled = await waitYielding {
            store.resume.resyncCount == beforeCount + 1
                && store.activeMessages.contains { $0.content == "离开期间的回复 1" }
        }
        #expect(reconciled == true)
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
}
