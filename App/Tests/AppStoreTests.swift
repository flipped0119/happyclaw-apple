import Foundation
import HappyClawKit
import Testing
@testable import HappyClaw

private final class InMemoryCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerCredentials?
    private var clearCount = 0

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
        lock.withLock {
            stored = nil
            clearCount += 1
        }
    }

    func currentClearCount() -> Int {
        lock.withLock { clearCount }
    }
}

private final class AppStoreMockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func makeJSONResponse(url: URL, status: Int = 200, body: String) -> (HTTPURLResponse, Data) {
    let resp = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
    )!
    return (resp, Data(body.utf8))
}

@Suite("AppStore", .serialized)
@MainActor
struct AppStoreTests {
    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AppStoreMockURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suiteName = "io.happyclaw.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        return (defaults, suiteName)
    }

    @Test("Demo mode populates workspaces, pinned sessions, files, and context usage")
    func demoModeBootstrapsState() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        store.enterDemoMode()

        #expect(store.isDemoMode == true)
        #expect(store.workspaces.count == 2)
        #expect(store.selectedWorkspace != nil)
        #expect(store.selectedSession != nil)
        #expect(!store.activeMessages.isEmpty)
        #expect(!store.activeFiles.isEmpty)
        #expect(store.activeContextUsage?.percentage != nil)
    }

    @Test("Creating a session and signing out updates store cleanly")
    func createSessionAndSignOut() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let savedCreds = ServerCredentials(
            serverURL: "https://claw.example.com",
            username: "alice",
            sessionToken: "tok.sig"
        )
        let keychain = InMemoryCredentialStore(savedCreds)
        let store = AppStore(keychain: keychain, userDefaults: defaults, autoRestore: false)
        store.enterDemoMode()
        store.inspectorPresented = true
        store.composerText = "unsent demo text"
        let wsJid = try #require(store.selectedWorkspaceJid)
        let beforeCount = store.sessionsByWorkspace[wsJid]?.count ?? 0

        await store.createSession(in: wsJid)
        let afterCount = store.sessionsByWorkspace[wsJid]?.count ?? 0
        #expect(afterCount == beforeCount + 1)

        await store.signOut()
        #expect(store.connectionState == .signedOut)
        #expect(store.workspaces.isEmpty)
        #expect(store.expandedWorkspaces.isEmpty)
        #expect(store.filesByWorkspace.isEmpty)
        #expect(store.contextUsageBySessionKey.isEmpty)
        #expect(store.composerText.isEmpty)
        #expect(store.inspectorPresented == false)
        #expect(store.selectedSessionId == nil)
        // Exiting demo mode must not wipe saved real-server credentials.
        #expect(keychain.load() == savedCreds)
        #expect(keychain.currentClearCount() == 0)
    }

    @Test("Theme preferences map accurately to ColorScheme and persist via UserDefaults")
    func themePreferenceMappingAndPersistence() throws {
        #expect(HappyClawColorSchemePreference.system.preferredColorScheme == nil)
        #expect(HappyClawColorSchemePreference.light.preferredColorScheme == .light)
        #expect(HappyClawColorSchemePreference.dark.preferredColorScheme == .dark)
        #expect(HappyClawAccentTheme.allCases.count == 3)

        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let firstStore = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        firstStore.accentTheme = .orange
        firstStore.colorSchemePreference = .dark

        let reloadedStore = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        #expect(reloadedStore.accentTheme == .orange)
        #expect(reloadedStore.colorSchemePreference == .dark)
    }

    @Test("Session restore preserves Keychain on transient errors and clears only on 401")
    func restoreSessionKeychainBehavior() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        let creds = ServerCredentials(
            serverURL: "https://claw.example.com",
            username: "alice",
            sessionToken: "tok.sig"
        )
        let keychain = InMemoryCredentialStore(creds)
        let store = AppStore(
            keychain: keychain,
            userDefaults: defaults,
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )

        // 1. Offline / transient network failure must keep Keychain intact.
        AppStoreMockURLProtocol.handler = { _ in
            throw URLError(.notConnectedToInternet)
        }
        await store.restoreSavedSessionNow()
        #expect(store.connectionState == .signedOut)
        #expect(keychain.load() == creds)
        #expect(keychain.currentClearCount() == 0)
        #expect(store.authError != nil)

        // 2. Temporary 503 outage must also keep Keychain intact.
        AppStoreMockURLProtocol.handler = { req in
            makeJSONResponse(url: req.url!, status: 503, body: #"{"error":"Service Unavailable"}"#)
        }
        await store.restoreSavedSessionNow()
        #expect(store.connectionState == .signedOut)
        #expect(keychain.load() == creds)
        #expect(keychain.currentClearCount() == 0)

        // 3. Explicit 401 Unauthorized must clear stale Keychain credentials.
        AppStoreMockURLProtocol.handler = { req in
            makeJSONResponse(url: req.url!, status: 401, body: #"{"error":"Unauthorized"}"#)
        }
        await store.restoreSavedSessionNow()
        #expect(store.connectionState == .signedOut)
        #expect(keychain.load() == nil)
        #expect(keychain.currentClearCount() == 1)
        #expect(store.authError == "上次登录会话已过期，请重新登录。")
    }

    @Test("Reconciles agentReply and persisted newMessage in either order without duplicates")
    func reconcilesAssistantRepliesAcrossOrders() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        let key = SessionAddress.runtimeJid(workspaceJid: "web:ios", sessionId: "s1")

        // Order A: stream + agentReply first, then persisted new_message with DB id.
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_start")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_delta", text: "分析中")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_end", thinkingDurationMs: 120)))
        store.handleSocketEvent(.agentReply(chatJid: key, text: "已完成修复", runId: "run-1"))
        store.handleSocketEvent(
            .newMessage(
                chatJid: key,
                message: ChatMessage(
                    id: "db-msg-1",
                    chatJid: key,
                    sender: "assistant",
                    senderName: "HappyClaw",
                    content: "已完成修复",
                    timestamp: "2026-12-05T10:00:00Z",
                    isFromMe: true
                )
            )
        )

        let afterFirst = store.messagesBySessionKey[key] ?? []
        #expect(afterFirst.count == 1)
        #expect(afterFirst[0].id == "db-msg-1")
        #expect(afterFirst[0].steps?.count == 1)

        // Order B: persisted new_message arrives first, then agentReply attaches streamed steps.
        store.handleSocketEvent(
            .newMessage(
                chatJid: key,
                message: ChatMessage(
                    id: "user-2",
                    chatJid: key,
                    sender: "u1",
                    senderName: "Alice",
                    content: "继续",
                    timestamp: "2026-12-05T10:01:00Z",
                    isFromMe: false
                )
            )
        )
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-2"))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "tool_use_start", toolUseId: "t1", toolName: "Read")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "tool_result", toolUseId: "t1", toolResultPreview: "ok", isError: false)))
        store.handleSocketEvent(
            .newMessage(
                chatJid: key,
                message: ChatMessage(
                    id: "db-msg-2",
                    chatJid: key,
                    sender: "assistant",
                    senderName: "HappyClaw",
                    content: "已完成修复",
                    timestamp: "2026-12-05T10:01:05Z",
                    isFromMe: true
                )
            )
        )
        store.handleSocketEvent(.agentReply(chatJid: key, text: "已完成修复", runId: "run-2"))

        // Identical assistant text in a separate turn must be preserved as a second assistant message.
        let afterSecond = store.messagesBySessionKey[key] ?? []
        #expect(afterSecond.map(\.id) == ["db-msg-1", "user-2", "db-msg-2"])
        #expect(afterSecond[2].steps?.count == 1)
    }

    @Test("Failed message send restores composer draft instead of dropping user input")
    func failedSendRestoresComposerDraft() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            AppStoreMockURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )

        AppStoreMockURLProtocol.handler = { req in
            switch req.url?.path {
            case "/api/auth/login":
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "success": true,
                      "session_token": "tok.sig",
                      "user": { "id": "u1", "username": "alice", "role": "admin", "status": "active" }
                    }
                    """
                )
            case "/api/groups":
                return makeJSONResponse(url: req.url!, body: #"{"groups":{}}"#)
            case "/api/messages":
                throw URLError(.timedOut)
            default:
                return makeJSONResponse(url: req.url!, status: 404, body: "{}")
            }
        }

        await store.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")
        store.selectedWorkspaceJid = "web:ios"
        store.selectedSessionId = "s1"
        store.composerText = "不要丢失这段草稿"

        await store.sendCurrentDraft()
        #expect(store.composerText == "不要丢失这段草稿")
        #expect(store.chatError != nil)
    }
}
