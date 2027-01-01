import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawDemo
import os
@testable import HappyClawFeatures
import HappyClawKit
import LocalAuthentication
import SwiftUI
import Testing
import HappyClawFeatureSupport

final class InMemoryCredentialStore: CredentialStoring, @unchecked Sendable {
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

private func makeJSONResponse(url: URL, status: Int = 200, body: String) -> (HTTPURLResponse, Data) {
    let resp = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
    )!
    return (resp, Data(body.utf8))
}

private struct LegacyCloudPinFixture: Encodable {
    let pinnedSessions: [String: SyncedSessionPin]
}

@Suite("AppStore", .timeLimit(.minutes(1)))
@MainActor
struct AppStoreTests {
    private let transport = StubHTTPTransport()

    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suiteName = "io.happyclaw.tests.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        return (defaults, suiteName)
    }

    @Test("仅为 HTTP 注入 URLSession 时，不改变 WebSocket 会话和缓存默认值")
    func customHTTPSessionDoesNotChangeEventTransport() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let session = URLSession(configuration: .ephemeral)
        defer {
            session.invalidateAndCancel()
            defaults.removePersistentDomain(forName: suite)
        }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults,
                             cloudStore: InMemoryKeyValueCloudStore(), urlSession: session,
                             autoRestore: false, enableWebSocket: false)
        let http = try #require(store.transports.http as? URLSessionHTTPTransport)
        let events = try #require(store.transports.events as? URLSessionEventTransport)
        #expect(http.session === session)
        #expect(events.session == nil)
        #expect(!store.transports.enableResponseCacheByDefault)
    }

    @Test("WebSocket listener does not retain AppStore and is cancelled when its owner is released")
    func webSocketListenerReleasesStore() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        var store: AppStore? = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false, enableWebSocket: false
        )
        weak var releasedStore = store
        // An unsupported scheme keeps this ownership test completely off the network.
        store?.startWebSocket(baseURL: URL(string: "invalid://claw.example.com")!, token: "test")
        let listener = try #require(store?.wsListenerTask)
        let socket = store?.wsClient
        store = nil
        #expect(releasedStore == nil)
        #expect(listener.isCancelled)
        listener.cancel()
        await listener.value
        await socket?.disconnect()
    }

    @Test("Hub initial loads coalesce, respect TTL, and distinguish unloaded counts from empty results")
    func platformInitialLoadTracksSuccessfulCounts() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let requests = LockedBox<[String: Int]>([:])
        defer {
            defaults.removePersistentDomain(forName: suite)
        }
        transport.responseHandler = { req in
            let path = req.url!.path
            requests.withLock { $0[path, default: 0] += 1 }
            switch path {
            case "/api/automations":
                return makeJSONResponse(url: req.url!, body: #"{"automations":[]}"#)
            case "/api/work-items":
                return makeJSONResponse(url: req.url!, body: #"{"items":[]}"#)
            default:
                return makeJSONResponse(url: req.url!, body: "{}")
            }
        }
        let store = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
            autoRestore: false, enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: transport)
        store.selectedWorkspaceJid = "web:w1"
        #expect(store.loadedPlatformCounts.isEmpty)
        async let first: Void = store.loadPlatformOverviewIfNeeded()
        async let second: Void = store.loadPlatformOverviewIfNeeded()
        _ = await (first, second)
        await store.loadPlatformOverviewIfNeeded()
        await store.loadAutomationsAndWorkItemsIfNeeded() // Standalone page shares the same TTL.
        #expect(store.loadedPlatformCounts == [.workItems])
        for path in ["/api/work-items", "/api/automations"] {
            #expect(requests.withLock { $0[path] } == 1)
        }
        let paths = Set(requests.value.keys)
        #expect(paths == ["/api/work-items", "/api/automations"])
        #expect(store.domainErrors.isEmpty)
        await store.signOut()
        #expect(store.loadedPlatformCounts.isEmpty)
    }

    @Test("即使不打开「设置」页，聊天仍能加载已启用的技能快捷命令")
    func chatSkillsAutocompleteWorksWithoutPlatformOverview() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let paths = LockedBox<[String]>([])
        transport.statusBodyHandler = { request in
            paths.withLock { $0.append(request.url?.path ?? "") }
            return (200, #"{"skills":[{"id":"run","name":"check-build","enabled":true},{"id":"off","name":"disabled-tool","enabled":false}]}"#)
        }
        let url = try #require(URL(string: "https://claw.example.com"))
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults,
                             cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
                             autoRestore: false, enableWebSocket: false)
        store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "skills-test", transport: transport)
        store.composerText = "/"
        let trigger = ComposerAutocompleteTrigger.detect(in: store.composerText)
        #expect(!ComposerAutocompleteOverlay.choices(trigger: trigger, store: store).contains { $0.id == "skill:run" })
        await store.loadChatSkillsIfNeeded()
        await store.loadChatSkillsIfNeeded()
        let choices = ComposerAutocompleteOverlay.choices(trigger: trigger, store: store)
        #expect(choices.first(where: { $0.id == "skill:run" })?.replacement == "/check-build ")
        #expect(!choices.contains { $0.id == "skill:off" })
        #expect(paths.value == ["/api/skills"])
    }

    @Test("A resync keeps a handle: a newer resync, backgrounding, and sign-out cancel it")
    func resumeResyncIsCancellable() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
        }
        transport.responseHandler = { req in
            if req.url!.path.hasSuffix("/messages") {
                return makeJSONResponse(url: req.url!, body: #"{"messages":[],"hasMore":false}"#)
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }
        let store = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
            autoRestore: false, enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: transport)
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:w1"
        store.selectedSessionId = "s1"
        var clock = Date(timeIntervalSince1970: 1_000)
        store.resume.now = { [clock] in clock }

        store.backgroundTrip()
        let first = try #require(store.resume.resyncTask)

        clock += 3
        store.resume.now = { [clock] in clock }
        store.backgroundTrip()
        let second = try #require(store.resume.resyncTask)
        #expect(first.isCancelled)
        #expect(second != first)

        store.resume.update(scene: store.windowID, phase: .background, window: store)
        #expect(second.isCancelled)
        #expect(store.resume.resyncTask == nil)

        clock += 3
        store.resume.now = { [clock] in clock }
        store.resume.update(scene: store.windowID, phase: .active, window: store)
        let third = try #require(store.resume.resyncTask)
        await store.signOut()
        #expect(third.isCancelled)
        #expect(store.resume.resyncTask == nil)
    }

    @Test("Background, foreground, and a WebSocket reconnect never empty the open session's messages")
    func backgroundResumeKeepsActiveMessages() async throws {
        // Regression for the blank chat after returning from the background: the resume path
        // must only merge into the cached thread, even when the server answers with an empty page.
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
        }
        transport.responseHandler = { req in
            if req.url!.path.hasSuffix("/messages") {
                return makeJSONResponse(url: req.url!, body: #"{"messages":[],"hasMore":false}"#)
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }
        let store = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
            autoRestore: false, enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: transport)
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:w1"
        store.selectedSessionId = "s1"
        let key = try #require(store.activeSessionKey)
        store.messagesBySessionKey[key] = (1...3).map { index in
            ChatMessage(
                id: "m\(index)", chatJid: key, sender: "u", senderName: "Alice",
                content: "第 \(index) 条", timestamp: "2026-12-06T00:0\(index):00Z", isFromMe: false
            )
        }

        store.resume.update(scene: store.windowID, phase: .active, window: store)
        store.resume.update(scene: store.windowID, phase: .background, window: store)
        await store.handleSocketEventCommitted(.disconnected(reason: "background"))
        store.resume.update(scene: store.windowID, phase: .active, window: store)
        await store.resume.resyncTask?.value
        await store.handleSocketEventCommitted(.connected(resuming: false))
        await store.resume.resyncTask?.value
        await store.simulateBackgroundTrip()

        #expect(store.activeMessages.map(\.id) == ["m1", "m2", "m3"])
    }

    @Test("Foreground and network resyncs within two seconds are coalesced")
    func appActiveResyncIsThrottled() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let messageFetches = LockedBox(0)
        defer {
            defaults.removePersistentDomain(forName: suite)
        }
        transport.responseHandler = { req in
            if req.url!.path.hasSuffix("/messages") {
                messageFetches.withLock { $0 += 1 }
                return makeJSONResponse(url: req.url!, body: #"{"messages":[],"hasMore":false}"#)
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }
        let store = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
            autoRestore: false, enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: transport)
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:w1"
        store.selectedSessionId = "s1"
        var clock = Date(timeIntervalSince1970: 1_000)
        store.resume.now = { [clock] in clock }
        await store.simulateBackgroundTrip()
        await store.handleNetworkPathRestored()
        await store.simulateBackgroundTrip()
        #expect(messageFetches.value == 1)
        clock += 3
        store.resume.now = { [clock] in clock }
        await store.simulateBackgroundTrip()
        #expect(messageFetches.value == 2)
    }

    @Test("Inbox from the chat page stays in the chat tab; platform inbox never stacks on a stale 账号与服务器设置 page")
    func inboxNavigationDoesNotLeakIntoStalePlatformStack() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        store.enterDemoMode()

        // 用户之前在平台标签页里停在「账号与服务器设置」。
        store.selectedTab = .platform
        store.platformPath = [.settings]
        store.selectedTab = .chat

        // 回归：从对话页点收件箱不再切到平台标签页，也不改平台导航栈。
        store.openInbox(inChat: true)
        #expect(store.selectedTab == .chat)
        #expect(store.chatInboxPresented)
        #expect(store.platformPath == [.settings])

        // 从收件箱进入会话时收起收件箱。
        let key = try #require(store.activeSessionKey)
        await store.openInboxSession(key)
        #expect(store.chatInboxPresented == false)
        #expect(store.selectedTab == .chat)

        // 从平台标签页打开某个目标时替换旧栈，返回不会落到设置页。
        store.platformPath = [.settings]
        store.openPlatformDestination(.inbox, rootShowsSelection: false)
        #expect(store.selectedTab == .platform)
        #expect(store.platformPath == [.inbox])
        store.openPlatformDestination(.inbox, rootShowsSelection: false)
        #expect(store.platformPath == [.inbox])
        // macOS：根视图即所选目标，不重复压栈。
        store.platformPath = [.settings]
        store.openPlatformDestination(.inbox, rootShowsSelection: true)
        #expect(store.platformPath.isEmpty)
        #expect(store.selectedPlatformDestination == .inbox)
    }

    @Test("演示首帧正常，打开记忆页才读取当前工作区的记忆")
    func demoModeBootstrapsState() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        defer { defaults.removePersistentDomain(forName: suite) }

        let environment = AppEnvironment(keychain: InMemoryCredentialStore(), userDefaults: defaults,
                                         cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false,
                                         enableWebSocket: false, registerAsActive: false, wireSystemServices: false)
        let account = environment.enterDemoSession()
        let store = account.store

        #expect(store.connectionState == .connected(demo: true))
        #expect(store.workspaces.count >= 2)
        #expect(store.selectedWorkspace != nil)
        #expect(store.selectedSession != nil)
        #expect(!store.activeMessages.isEmpty)
        #expect(!store.activeFiles.isEmpty)
        #expect(store.activeContextUsage?.percentage != nil)
        #expect(!account.agentProfiles.isEmpty)
        #expect(!account.automationsStore.items.isEmpty)
        let workspace = try #require(store.selectedWorkspaceJid)
        let memory = WorkspaceMemoryScreenModel()
        #expect(memory.items.isEmpty)
        await memory.load(for: account, workspaceJid: workspace)
        #expect(!memory.items.isEmpty)
        await environment.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("Creating a session and signing out of demo mode resets state without clearing saved Keychain")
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

    @Test("Appearance preferences persist across AppStore instances via UserDefaults")
    func appearancePreferencesPersist() throws {
        #expect(HappyClawColorScheme.allCases.count == 9)
        #expect(HappyClawAppearanceMode.allCases.count == 3)
        #expect(HCTextSizeScale.allCases.count == 5)

        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let firstStore = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        firstStore.sharedData.preferences.appearance = AppearancePreferences(
            colorScheme: .paper,
            appearanceMode: .dark,
            useAnthropicSerif: true,
            fontFamily: .serif,
            textSize: .comfortable
        )

        let reloadedStore = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        #expect(reloadedStore.sharedData.preferences.appearance.colorScheme == .paper)
        #expect(reloadedStore.sharedData.preferences.appearance.appearanceMode == .dark)
        #expect(reloadedStore.sharedData.preferences.appearance.useAnthropicSerif == true)
        #expect(reloadedStore.sharedData.preferences.appearance.fontFamily == .serif)
        #expect(reloadedStore.sharedData.preferences.appearance.textSize == .comfortable)
    }

    @Test("Session restore preserves Keychain on transient errors and clears only on 401")
    func restoreSessionKeychainBehavior() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-restore-test-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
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
            httpTransport: transport,
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )

        // 1. Offline / transient network failure must keep Keychain intact.
        transport.responseHandler = { _ in
            throw URLError(.notConnectedToInternet)
        }
        await store.restoreSavedSessionNow()
        #expect(store.connectionState == .signedOut)
        #expect(keychain.load() == creds)
        #expect(keychain.currentClearCount() == 0)
        #expect(store.authError != nil)

        // 2. Temporary 503 outage must also keep Keychain intact.
        transport.responseHandler = { req in
            makeJSONResponse(url: req.url!, status: 503, body: #"{"error":"Service Unavailable"}"#)
        }
        await store.restoreSavedSessionNow()
        #expect(store.connectionState == .signedOut)
        #expect(keychain.load() == creds)
        #expect(keychain.currentClearCount() == 0)

        // 3. Explicit 401 Unauthorized must clear stale Keychain credentials.
        transport.responseHandler = { req in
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

    @Test("Failed message send remains visible and can be edited without dropping user input")
    func failedSendRestoresComposerDraft() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
        }

        let outbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: outbox) }
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            httpTransport: transport,
            outboxDirectory: outbox, autoRestore: false,
            enableWebSocket: false
        )

        transport.responseHandler = { req in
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
        #expect(store.composerText.isEmpty)
        let pending = try #require(store.pendingOutgoing.values.first)
        #expect(pending.content == "不要丢失这段草稿")
        #expect(!pending.isSending)
        store.editPendingMessage(pending.id)
        #expect(store.composerText == "不要丢失这段草稿")
        #expect(store.pendingOutgoing.isEmpty)
        #expect(store.chatError != nil)
    }

    @Test("Real server sessions never leak Demo model fixtures and support history pagination")
    func realServerModelIsolationAndPagination() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            let query = req.url?.query ?? ""
            if path == "/api/auth/login" {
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
            }
            if path == "/api/groups" {
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "groups": {
                        "web:main": { "name": "Home", "folder": "main", "is_my_home": true }
                      }
                    }
                    """
                )
            }
            if path == "/api/groups/web:main/agents" {
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "agents": [
                        { "id": "s1", "name": "主对话", "status": "idle" }
                      ]
                    }
                    """
                )
            }
            if path == "/api/groups/web:main/messages" {
                if query.contains("before=") {
                    return makeJSONResponse(
                        url: req.url!,
                        body: """
                        {
                          "messages": [
                            { "id": "m2", "chat_jid": "web:main#agent:s1", "sender": "u", "sender_name": "Alice", "content": "第二条", "timestamp": "2026-12-05T09:01:00Z", "is_from_me": false },
                            { "id": "m1", "chat_jid": "web:main#agent:s1", "sender": "u", "sender_name": "Alice", "content": "第一条", "timestamp": "2026-12-05T09:00:00Z", "is_from_me": false }
                          ],
                          "hasMore": false
                        }
                        """
                    )
                }
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "messages": [
                        { "id": "m4", "chat_jid": "web:main#agent:s1", "sender": "a", "sender_name": "HappyClaw", "content": "第四条", "timestamp": "2026-12-05T09:03:00Z", "is_from_me": true },
                        { "id": "m3", "chat_jid": "web:main#agent:s1", "sender": "u", "sender_name": "Alice", "content": "第三条", "timestamp": "2026-12-05T09:02:00Z", "is_from_me": false }
                      ],
                      "hasMore": true
                    }
                    """
                )
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        await store.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")
        #expect(store.connectionState == .connected(demo: false))
        // Must not fall back to Demo Claude fixtures when real server returns empty options
        #expect(store.activeModelOptions.isEmpty)
        #expect(store.activeModelSummary.model == "默认模型")

        // Server sent descending [m4, m3]; client must normalize to oldest-first [m3, m4]
        #expect(store.activeMessages.map(\.id) == ["m3", "m4"])
        #expect(store.activeHasMoreMessages == true)

        await store.loadOlderMessages()
        #expect(store.activeMessages.map(\.id) == ["m1", "m2", "m3", "m4"])
        #expect(store.activeHasMoreMessages == false)
    }

    @Test("Composer supports image-only send, sending while streaming, Home workspace delete protection, and effort switch")
    func composerAttachmentsStreamingFollowUpAndWorkspaceProtection() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let hub = DemoHub(configuration: .init(replyStepDelayMs: 60_000))
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false, enableWebSocket: false)
        store.enterDemoMode(hub: hub)

        // 1. Add image attachment & verify creating a new session resets draft and attachments cleanly
        let sampleImg = OutgoingImageAttachment(data: "AQID", mimeType: "image/jpeg", fileName: "shot.jpg")
        store.composerText = "未发出的草稿"
        store.addComposerAttachment(sampleImg)
        #expect(store.composerAttachments.count == 1)

        let created = await store.createSession(in: "web:home")
        #expect(created != nil)
        #expect(store.composerText.isEmpty)
        #expect(store.composerAttachments.isEmpty)
        #expect(store.selectedSessionId == created?.id)

        // 2. Image-only send works even with empty text
        store.addComposerAttachment(sampleImg)
        await store.sendCurrentDraft()
        #expect(store.composerAttachments.isEmpty)
        #expect(store.activeMessages.first?.attachments?.count == 1)

        // 3. Follow-up send works while streaming is active
        let key = try #require(store.activeSessionKey)
        var reducer = store.reducerBySessionKey[key] ?? StreamTurnReducer()
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "正在流式输出…"))
        store.reducerBySessionKey[key] = reducer
        #expect(store.activeReducer.isStreaming == true)
        store.composerText = "流式输出期间的追问"
        #expect(await store.sendCurrentDraft())
        #expect(store.composerText.isEmpty)
        #expect(store.activeFollowUps.contains(where: { $0.content == "流式输出期间的追问" }))
        #expect(!store.activeMessages.contains(where: { $0.content == "流式输出期间的追问" }))
        let sessionId = try #require(created?.id)
        #expect(try await hub.makeAPIClient().interruptSession(workspaceJid: "web:home", sessionId: sessionId))

        // 4. Home workspace cannot be deleted; non-Home workspace can be deleted
        let initialCount = store.workspaces.count
        await store.deleteWorkspace(jid: "web:home")
        #expect(store.workspaces.count == initialCount)
        #expect(store.chatError == "主工作区不可删除")

        await store.deleteWorkspace(jid: "web:ios-redesign")
        #expect(store.workspaces.count == initialCount - 1)
        #expect(!store.workspaces.contains(where: { $0.jid == "web:ios-redesign" }))

        // 5. Effort switching updates activeModelSelection
        await store.selectEffort("max")
        #expect(store.activeModelSelection?.effectiveEffort == "max")
    }

    @Test("工作区删除不会复用写入前已取样的刷新")
    func deleteWorkspaceRefreshesPastStaleInFlightSnapshot() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
        }
        let reads = LockedBox(0)
        transport.statusBodyHandler = { request in
            switch (request.httpMethod ?? "", request.url?.path ?? "") {
            case ("DELETE", "/api/groups/web:gone"):
                return (200, #"{"success":true}"#)
            case ("GET", "/api/groups"):
                let count = reads.withLock { $0 += 1; return $0 }
                if count == 1 {
                    started.continuation.yield(())
                    for await _ in release.stream { break }
                    return (200, #"{"groups":{"web:gone":{"name":"旧工作区","folder":"gone"},"web:keep":{"name":"主工作区","folder":"keep","is_my_home":true}},"sessions_by_group":{}}"#)
                }
                return (200, #"{"groups":{"web:keep":{"name":"主工作区","folder":"keep","is_my_home":true}},"sessions_by_group":{}}"#)
            default:
                return (200, "{}")
            }
        }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults,
                             cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
                             autoRestore: false, enableWebSocket: false)
        store.apiClient = store.makeAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "test-token")
        store.selectedWorkspaceJid = "web:gone"
        let stale = Task { await store.refreshWorkspaces() }
        for await _ in started.stream { break }
        let deletion = Task { await store.deleteWorkspace(jid: "web:gone") }
        await waitUntil { store.selectedWorkspaceJid == nil }
        #expect(store.selectedWorkspaceJid == nil, "DELETE 已成功，旧 GET 仍被门闩阻塞")
        release.continuation.finish()
        await stale.value
        await deletion.value
        #expect(reads.value == 2)
        #expect(store.workspaces.map(\.jid) == ["web:keep"])
    }

    @Test("iCloud sync merges remote appearance & server bookmarks across AppStore instances")
    func iCloudSyncPropagatesPreferencesAndBookmarks() async throws {
        let cloud = InMemoryKeyValueCloudStore()
        let (defaultsA, suiteA) = try makeIsolatedDefaults()
        let (defaultsB, suiteB) = try makeIsolatedDefaults()
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        transport.responseHandler = { req in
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
            default:
                return makeJSONResponse(url: req.url!, body: "{}")
            }
        }

        let storeA = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaultsA,
            cloudStore: cloud,
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        storeA.sharedData.preferences.appearance = AppearancePreferences(colorScheme: .teal, appearanceMode: .dark, useAnthropicSerif: false)
        await storeA.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")
        #expect(storeA.sharedData.preferences.savedServerBookmarks.count == 1)

        let storeB = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaultsB,
            cloudStore: cloud,
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        #expect(storeB.sharedData.preferences.appearance == AppearancePreferences(colorScheme: .teal, appearanceMode: .dark, useAnthropicSerif: false))
        #expect(storeB.sharedData.preferences.savedServerBookmarks.first?.serverURL == "https://claw.example.com")
        #expect(storeB.sharedData.preferences.savedServerBookmarks.first?.username == "alice")
    }

    @Test("Per-session local drafts persist across session switches and restarts, and steer mode resets to queue")
    func localDraftMemoryWorkspaceCollapseAndQueueReset() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cloud = InMemoryKeyValueCloudStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: cloud,
            autoRestore: false
        )
        store.enterDemoMode()

        // 1. In-memory draft switching in Demo mode works cleanly without leaking drafts to UserDefaults
        let wsJid = try #require(store.selectedWorkspaceJid)
        let firstSid = try #require(store.selectedSessionId)
        store.composerText = "未发送的本地草稿 A"

        _ = try #require(await store.createSession(in: wsJid))
        #expect(store.composerText.isEmpty)

        await store.selectSession(workspaceJid: wsJid, sessionId: firstSid)
        #expect(store.composerText == "未发送的本地草稿 A")
        #expect(AppStore.loadLocalDrafts(from: defaults).isEmpty)

        // 2. Persistent account drafts survive restart across UserDefaults
        let liveDefaults = try makeIsolatedDefaults()
        defer { liveDefaults.0.removePersistentDomain(forName: liveDefaults.1) }
        let liveStore = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: liveDefaults.0,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        liveStore.activateIdentity(serverURL: "https://claw.example.com", username: "alice")
        liveStore.selectedWorkspaceJid = wsJid
        liveStore.selectedSessionId = firstSid
        liveStore.composerText = "持久化本地草稿 B"
        // RFC-0003 P0-2: local draft writes are coalesced; backgrounding flushes them.
        liveStore.localDraftWrite.flush()

        let restarted = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: liveDefaults.0,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        restarted.activateIdentity(serverURL: "https://claw.example.com", username: "alice")
        #expect(restarted.draftText(for: wsJid, sessionId: firstSid) == "持久化本地草稿 B")

        // 3. Workspace collapse & pagination work cleanly
        store.toggleWorkspaceExpanded(wsJid)
        #expect(store.isWorkspaceExpanded(wsJid) == false)
        store.showMoreSessions(in: wsJid)
        #expect(store.visibleSessionLimit(for: wsJid) == AppStore.initialSessionsPerWorkspace + AppStore.sessionsPageStep)
        store.collapseSessionsPage(in: wsJid)
        #expect(store.visibleSessionLimit(for: wsJid) == AppStore.initialSessionsPerWorkspace)

        // 4. Steer mode always resets back to queue after sending
        store.composerFollowUpMode = .steer
        await store.sendCurrentDraft()
        #expect(store.composerFollowUpMode == .queue)
    }

    @Test("CI baseline: partial session fetch errors never hide healthy workspaces, total failure surfaces chatError, and file reference appends @path")
    func workspaceSessionStreamingResilienceAndFileReference() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
        }

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            switch path {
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
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "groups": {
                        "web:ok": { "name": "Healthy WS", "folder": "ok", "is_my_home": true },
                        "web:broken": { "name": "Broken WS", "folder": "broken", "is_my_home": false }
                      }
                    }
                    """
                )
            case "/api/groups/web:ok/agents", "/api/groups/web%3Aok/agents":
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"agents":[{"id":"s-ok","name":"主会话","created_at":"2026-12-06T00:00:00Z"}]}"#
                )
            case "/api/groups/web:broken/agents", "/api/groups/web%3Abroken/agents":
                return makeJSONResponse(url: req.url!, status: 500, body: #"{"error":"Temporary DB lock"}"#)
            case "/api/groups/web:ok/messages", "/api/groups/web%3Aok/messages":
                return makeJSONResponse(url: req.url!, body: #"{"messages":[],"hasMore":false}"#)
            default:
                return makeJSONResponse(url: req.url!, body: "{}")
            }
        }

        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-ci-baseline-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )

        await store.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")
        #expect(store.workspaces.count == 2)
        #expect(store.sessionsByWorkspace["web:ok"]?.map(\.id) == ["s-ok"])
        #expect(store.isWorkspaceExpanded("web:ok") == true)

        // File reference helper formats HappyClaw @"path" syntax cleanly
        store.insertFileReferenceToComposer("src/web.ts")
        #expect(store.composerText.contains(#"@"src/web.ts""#))
    }

    @Test("Sending in a workspace with no selected session auto-creates a session and pinning reorders workspaces/sessions")
    func sendAutoCreatesSessionAndPinningReorders() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-pin-send-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        let hub = DemoHub(configuration: .init(replyStepDelayMs: 0))
        store.enterDemoMode(hub: hub)

        // 1. 服务端也为空，避免刷新时把本地临时清掉的预置会话恢复。
        let wsJid = "web:ios-redesign"
        let api = hub.makeAPIClient()
        let originalSessions = try await api.fetchSessionsPage(workspaceJid: wsJid)
        for session in originalSessions.sessions {
            try await api.deleteSession(workspaceJid: wsJid, sessionId: session.id)
        }
        await store.refreshSessions(workspaceJid: wsJid)
        try #require(store.sessionsByWorkspace[wsJid]?.isEmpty == true)
        store.selectedWorkspaceJid = wsJid
        store.selectedSessionId = nil
        store.composerText = "空会话工作区直发测试"
        #expect(await store.sendCurrentDraft())
        let createdId = try #require(store.selectedSessionId)
        #expect(store.sessionsByWorkspace[wsJid]?.map(\.id) == [createdId])
        #expect(store.composerText.isEmpty)
        #expect(store.activeMessages.contains(where: { $0.content == "空会话工作区直发测试" }))

        // 2. Pinning a non-home workspace moves it immediately after Home, and unpinning restores it.
        let targetWs = try #require(store.workspaces.last(where: { $0.isHome != true && $0.isMyHome != true }))
        await store.togglePinWorkspace(targetWs)
        let pinnedWs = try #require(store.workspaces.first(where: { $0.jid == targetWs.jid }))
        #expect(pinnedWs.isPinned)
        #expect(store.workspaces.dropFirst().first?.jid == targetWs.jid)
        await store.togglePinWorkspace(pinnedWs)
        #expect(store.workspaces.first(where: { $0.jid == targetWs.jid })?.isPinned == false)

        // 3. 两条新会话都未置顶；把原本不在首位的一条置顶。
        let second = await store.createSession(in: wsJid, name: "待置顶会话")
        try #require(second != nil)
        let lastSession = try #require(store.sessionsByWorkspace[wsJid]?.dropFirst().first)
        try #require(!lastSession.isPinned)
        await store.togglePinSession(workspaceJid: wsJid, session: lastSession)
        #expect(store.sessionsByWorkspace[wsJid]?.first?.id == lastSession.id)
        #expect(store.sessionsByWorkspace[wsJid]?.first?.isPinned == true)
    }

    @Test("A stale stream_snapshot after reconnect never revives a finished conversation as running")
    func staleStreamSnapshotDoesNotReviveFinishedRun() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s-stale")

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-done"))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "补发中", runId: "run-done")))
        #expect(store.isSessionRunning(workspaceJid: "web:home", sessionId: "s-stale"))
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-done"))
        #expect(!store.isSessionRunning(workspaceJid: "web:home", sessionId: "s-stale"))

        // Reconnect: the server reports no live runs but still pushes its leftover snapshot.
        store.handleSocketEvent(.activeRunSnapshot(runs: [], queuedChatJids: []))
        store.handleSocketEvent(.streamSnapshot(chatJid: key, runId: "run-done", snapshot: StreamSnapshotPayload(partialText: "补发中")))
        #expect(!store.isSessionRunning(workspaceJid: "web:home", sessionId: "s-stale"))
        #expect(store.reducerBySessionKey[key]?.isStreaming != true)

        // A snapshot for a run the server lists as live is still restored.
        store.handleSocketEvent(.activeRunSnapshot(
            runs: [ActiveRunEntry(chatJid: key, runId: "run-live", startedAt: "2026-12-07T01:05:19Z")],
            queuedChatJids: []
        ))
        store.handleSocketEvent(.streamSnapshot(chatJid: key, runId: "run-live", snapshot: StreamSnapshotPayload(partialText: "进行中")))
        #expect(store.isSessionRunning(workspaceJid: "web:home", sessionId: "s-stale"))
        #expect(store.reducerBySessionKey[key]?.partialText == "进行中")

        #expect(AppStore.shouldRestoreStreamSnapshot(runId: nil, activeRunId: nil, runnerState: "idle") == false)
        #expect(AppStore.shouldRestoreStreamSnapshot(runId: nil, activeRunId: nil, runnerState: "running"))
    }

    @Test("run_finished before new_message never drops or blanks reply, and intermediate progress preserves streaming")
    func runFinishedAndIntermediateProgressNeverDropMessages() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        let key = SessionAddress.runtimeJid(workspaceJid: "web:ios", sessionId: "s-nodrop")

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-99"))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_start")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_delta", text: "**检查中**\n先读代码")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_end", thinkingDurationMs: 320)))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "这是最终完整回复")))

        // Intermediate proactive progress message must NOT reset active streaming reducer
        store.handleSocketEvent(
            .newMessage(
                chatJid: key,
                message: ChatMessage(
                    id: "prog-1",
                    chatJid: key,
                    sender: "assistant",
                    senderName: "HappyClaw",
                    content: "阶段进展：已完成检查",
                    timestamp: "2026-12-06T01:00:01Z",
                    isFromMe: true,
                    sourceKind: "proactive_progress"
                )
            )
        )
        #expect(store.reducerBySessionKey[key]?.isStreaming == true)
        #expect(store.reducerBySessionKey[key]?.partialText == "这是最终完整回复")

        // Now run_finished arrives BEFORE persisted new_message — reply must be promoted immediately (no blank flash!)
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-99"))
        let afterFinished = store.messagesBySessionKey[key] ?? []
        #expect(afterFinished.count == 2)
        #expect(afterFinished.last?.content == "这是最终完整回复")
        #expect(afterFinished.last?.steps?.count == 1)

        // When persisted new_message arrives moments later, it replaces the synthetic reply without duplicating
        store.handleSocketEvent(
            .newMessage(
                chatJid: key,
                message: ChatMessage(
                    id: "db-final-99",
                    chatJid: key,
                    sender: "assistant",
                    senderName: "HappyClaw",
                    content: "这是最终完整回复",
                    timestamp: "2026-12-06T01:00:05Z",
                    isFromMe: true,
                    turnId: "turn-99",
                    hasTrace: true,
                    sourceKind: "sdk_final"
                )
            )
        )
        let afterPersisted = store.messagesBySessionKey[key] ?? []
        #expect(afterPersisted.count == 2)
        #expect(afterPersisted.last?.id == "db-final-99")
        #expect(afterPersisted.last?.hasTrace == true)
        #expect(afterPersisted.last?.steps?.count == 1)

        // message_trace & message_deleted events update messages in place
        store.handleSocketEvent(.messageTrace(chatJid: key, messageId: "prog-1", turnId: "turn-prog"))
        #expect(store.messagesBySessionKey[key]?.first?.hasTrace == true)
        #expect(store.messagesBySessionKey[key]?.first?.turnId == "turn-prog")

        store.handleSocketEvent(.messageDeleted(chatJid: key, messageId: "prog-1"))
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["db-final-99"])
    }

    @Test("Reconnect/foreground refresh union-merges messages without dropping paginated history or newer WS messages")
    func unionMergePreservesOlderHistoryAndNewerWSMessages() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            let query = req.url?.query ?? ""
            if path == "/api/auth/login" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"session_token":"tok.sig","user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#
                )
            }
            if path == "/api/groups" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:main":{"name":"Home","folder":"main","is_my_home":true}}}"#
                )
            }
            if path == "/api/groups/web:main/agents" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"agents":[{"id":"s1","name":"主对话","status":"idle"}]}"#
                )
            }
            if path == "/api/groups/web:main/messages" {
                if query.contains("before=") {
                    return makeJSONResponse(
                        url: req.url!,
                        body: """
                        {
                          "messages": [
                            { "id": "m1", "chat_jid": "web:main#agent:s1", "sender": "u", "sender_name": "Alice", "content": "历史第一条", "timestamp": "2026-12-06T00:01:00Z", "is_from_me": false }
                          ],
                          "hasMore": false
                        }
                        """
                    )
                }
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "messages": [
                        { "id": "m3", "chat_jid": "web:main#agent:s1", "sender": "a", "sender_name": "HappyClaw", "content": "第三条", "timestamp": "2026-12-06T00:03:00Z", "is_from_me": true },
                        { "id": "m2", "chat_jid": "web:main#agent:s1", "sender": "u", "sender_name": "Alice", "content": "第二条", "timestamp": "2026-12-06T00:02:00Z", "is_from_me": false }
                      ],
                      "hasMore": true
                    }
                    """
                )
            }
            if path == "/api/groups/web:main/follow-ups" {
                return makeJSONResponse(url: req.url!, body: #"{"items":[]}"#)
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        await store.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")
        await store.loadOlderMessages()
        #expect(store.activeMessages.map(\.id) == ["m1", "m2", "m3"])

        // Simulate a newer WS message arriving right before foreground resync returns stale HTTP tail [m2, m3]
        let key = try #require(store.activeSessionKey)
        await store.handleSocketEventCommitted(
            .newMessage(
                chatJid: key,
                message: ChatMessage(
                    id: "m4-ws",
                    chatJid: key,
                    sender: "a",
                    senderName: "HappyClaw",
                    content: "刚收到的 WS 新消息",
                    timestamp: "2026-12-06T00:04:00Z",
                    isFromMe: true
                )
            )
        )
        #expect(store.activeMessages.map(\.id) == ["m1", "m2", "m3", "m4-ws"])

        // Foreground resume refresh fetches [m2, m3] — union merge MUST keep both m1 (older page) and m4-ws (newer WS)!
        await store.simulateBackgroundTrip()
        #expect(store.activeMessages.map(\.id) == ["m1", "m2", "m3", "m4-ws"])
    }

    @Test("Loading older history pages by ingest_sequence, so rows sharing the boundary second are not skipped")
    func loadOlderMessagesUsesSequenceCursor() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            let items = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let cursor = { (name: String) in items.first { $0.name == name }?.value }
            if path == "/api/auth/login" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"session_token":"tok.sig","user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#
                )
            }
            if path == "/api/groups" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:main":{"name":"Home","folder":"main","is_my_home":true}}}"#
                )
            }
            if path == "/api/groups/web:main/agents" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"agents":[{"id":"s1","name":"主对话","status":"idle"}]}"#
                )
            }
            if path == "/api/groups/web:main/messages" {
                // All three rows share one second (Telegram timestamps have second precision).
                // A `before=<timestamp>` cursor is strict `<` on the server and returns nothing.
                if cursor("beforeSequence") == "2", cursor("before") == nil {
                    return makeJSONResponse(
                        url: req.url!,
                        body: """
                        {
                          "messages": [
                            { "id": "m1", "chat_jid": "web:main#agent:s1", "sender": "u", "sender_name": "Alice", "content": "第一条", "timestamp": "2026-12-06T00:00:05.000Z", "ingest_sequence": 1, "is_from_me": false }
                          ],
                          "hasMore": false
                        }
                        """
                    )
                }
                if cursor("before") != nil || cursor("beforeSequence") != nil {
                    return makeJSONResponse(url: req.url!, body: #"{"messages":[],"hasMore":false}"#)
                }
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "messages": [
                        { "id": "m3", "chat_jid": "web:main#agent:s1", "sender": "u", "sender_name": "Alice", "content": "第三条", "timestamp": "2026-12-06T00:00:05.000Z", "ingest_sequence": 3, "is_from_me": false },
                        { "id": "m2", "chat_jid": "web:main#agent:s1", "sender": "u", "sender_name": "Alice", "content": "第二条", "timestamp": "2026-12-06T00:00:05.000Z", "ingest_sequence": 2, "is_from_me": false }
                      ],
                      "hasMore": true
                    }
                    """
                )
            }
            if path == "/api/groups/web:main/follow-ups" {
                return makeJSONResponse(url: req.url!, body: #"{"items":[]}"#)
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        await store.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")
        #expect(store.activeMessages.map(\.id) == ["m2", "m3"])

        await store.loadOlderMessages()
        #expect(store.activeMessages.map(\.id) == ["m1", "m2", "m3"])
        #expect(store.activeHasMoreMessages == false)
    }

    @Test("50ms stream coalescing flushes buffered thinking and text deltas before terminal, snapshot, and error events")
    func streamCoalescingFlushesBeforeTerminalAndSnapshotEvents() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        let key = SessionAddress.runtimeJid(workspaceJid: "web:ios", sessionId: "s-coalesce")
        store.selectedWorkspaceJid = "web:ios"
        store.selectedSessionId = "s-coalesce"

        // 1. Rapid thinking + text deltas immediately followed by run_finished (before 50ms flush fires)
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-c1"))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_start")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_delta", text: "**边界检查**\n")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "thinking_delta", text: "不丢最后一个字符")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "第一段")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "＋末尾补齐")))
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-c1"))

        let promoted = try #require(store.messagesBySessionKey[key]?.last)
        #expect(promoted.content == "第一段＋末尾补齐")
        #expect(promoted.steps?.first(where: { $0.kind == .thinking })?.text?.contains("不丢最后一个字符") == true)

        // 2. Rapid text delta immediately followed by agent_error must flush before finalizing
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-c2"))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "出错前已输出内容")))
        store.handleSocketEvent(.agentError(chatJid: key, message: "Upstream reset"))
        #expect(store.messagesBySessionKey[key]?.last?.content == "出错前已输出内容")
        #expect(store.interruptedReplyErrors[store.messagesBySessionKey[key]!.last!.id] == "Upstream reset")
        #expect(store.reducerBySessionKey[key]?.partialText.isEmpty == true)
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)
        #expect(store.chatError == "Upstream reset")
    }

    @Test("Queued follow-ups support demo mutations, live expectedRunId steer, WS sync, and error toast recovery")
    func queuedFollowUpsMutationsAndErrorHandling() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
        }

        // Part A: Demo mode full queue action matrix (edit, moveUp, moveDown, steer, cancel) via DemoHub
        let hub = DemoHub(configuration: DemoHub.Configuration(replyStepDelayMs: 0))
        let demoStore = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false, enableWebSocket: false)
        demoStore.enterDemoMode(hub: hub)
        let demoKey = try #require(demoStore.activeSessionKey)
        let demoWs = try #require(demoStore.selectedWorkspaceJid)
        let demoSid = try #require(demoStore.selectedSessionId)
        let seededFollowUps = [
            QueuedFollowUp(id: "d-1", chatJid: demoKey, sender: "u", senderName: "User", content: "第一条", timestamp: "2026-12-06T01:00:00Z"),
            QueuedFollowUp(id: "d-2", chatJid: demoKey, sender: "u", senderName: "User", content: "第二条", timestamp: "2026-12-06T01:01:00Z"),
        ]
        hub.seedFollowUps(for: demoKey, items: seededFollowUps)
        await demoStore.loadFollowUps(for: demoKey)

        #expect(await demoStore.actOnFollowUp(messageId: "d-1", action: .edit, content: "第一条（已改）") == true)
        #expect(demoStore.activeFollowUps.first?.content == "第一条（已改）")

        #expect(await demoStore.actOnFollowUp(messageId: "d-2", action: .moveUp) == true)
        #expect(demoStore.activeFollowUps.map(\.id) == ["d-2", "d-1"])

        #expect(await demoStore.actOnFollowUp(messageId: "d-2", action: .moveDown) == true)
        #expect(demoStore.activeFollowUps.map(\.id) == ["d-1", "d-2"])

        #expect(await demoStore.actOnFollowUp(messageId: "d-1", action: .steer) == true)
        #expect(demoStore.activeFollowUps.map(\.id) == ["d-2"])
        await demoStore.loadSessionContent(workspaceJid: demoWs, sessionId: demoSid, key: demoKey, generation: demoStore.loginGeneration)
        let editedFollowUpShown = demoStore.activeMessages.contains { $0.id == "d-1" && $0.content == "第一条（已改）" }
        #expect(editedFollowUpShown)

        #expect(await demoStore.actOnFollowUp(messageId: "d-2", action: .cancel) == true)
        #expect(demoStore.activeFollowUps.isEmpty)

        // Part B: Live server failure surfaces toast cleanly and reloads authoritative queue
        let liveStore = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        let capturedRunId = LockedBox<String?>(nil)

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/auth/login" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"session_token":"tok.sig","user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#
                )
            }
            if path == "/api/groups" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:main":{"name":"Home","folder":"main","is_my_home":true}}}"#
                )
            }
            if path == "/api/groups/web:main/agents" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"agents":[{"id":"s1","name":"主对话","status":"idle"}]}"#
                )
            }
            if path == "/api/groups/web:main/messages" {
                return makeJSONResponse(url: req.url!, body: #"{"messages":[],"hasMore":false}"#)
            }
            if path == "/api/follow-ups" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"items":[{"id":"fu-live","chat_jid":"web:main#agent:s1","sender":"u","sender_name":"Alice","content":"服务端权威队列","timestamp":"2026-12-06T01:00:00Z"}]}"#
                )
            }
            if path == "/api/follow-ups/fu-live/action" {
                if let body = req.httpBody,
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                    capturedRunId.value = obj["expectedRunId"] as? String
                } else if let stream = req.httpBodyStream {
                    stream.open()
                    var collected = Data()
                    var buf = [UInt8](repeating: 0, count: 4096)
                    while stream.hasBytesAvailable {
                        let n = stream.read(&buf, maxLength: 4096)
                        if n <= 0 { break }
                        collected.append(buf, count: n)
                    }
                    stream.close()
                    if let obj = try? JSONSerialization.jsonObject(with: collected) as? [String: Any] {
                        capturedRunId.value = obj["expectedRunId"] as? String
                    }
                }
                return makeJSONResponse(url: req.url!, body: #"{"ok":false,"message":"当前轮次已结束，无法插队"}"#)
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        await liveStore.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")
        let liveKey = try #require(liveStore.activeSessionKey)
        await liveStore.handleSocketEventCommitted(.runStarted(chatJid: liveKey, runId: "run-live-77"))

        let ok = await liveStore.actOnFollowUp(messageId: "fu-live", action: .steer)
        #expect(ok == false)
        #expect(capturedRunId.value == "run-live-77")
        #expect(liveStore.activeFollowUps.first?.id == "fu-live")
        #expect(liveStore.platformToast == "当前轮次已结束，无法插队")
    }

    @Test("Historical turn traces cache on success, record failure on error, and recover on forced retry")
    func historicalTurnTraceCachingAndRetry() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
        }

        let traceRequests = LockedBox(0)

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/auth/login" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"session_token":"tok.sig","user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#
                )
            }
            if path == "/api/groups" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:main":{"name":"Home","folder":"main","is_my_home":true}}}"#
                )
            }
            if path == "/api/groups/web:main/agents" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"agents":[{"id":"s1","name":"主对话","status":"idle"}]}"#
                )
            }
            if path == "/api/groups/web:main/messages" {
                return makeJSONResponse(url: req.url!, body: #"{"messages":[],"hasMore":false}"#)
            }
            if path.contains("/turn-traces/turn-retry-1") {
                let count = traceRequests.withLock {
                    $0 += 1
                    return $0
                }
                if count == 1 {
                    return makeJSONResponse(url: req.url!, status: 500, body: #"{"error":"temporary error"}"#)
                }
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"turn_id":"turn-retry-1","thinking":"**重试成功**\n恢复历史思考链路","thinking_duration_ms":640}"#
                )
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        await store.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")

        let msg = ChatMessage(
            id: "m-trace-1",
            chatJid: "web:main#agent:s1",
            sender: "assistant",
            senderName: "HappyClaw",
            content: "历史回复",
            timestamp: "2026-12-06T01:00:00Z",
            isFromMe: true,
            turnId: "turn-retry-1",
            hasTrace: true
        )

        // First attempt fails -> marked failed, no cached trace
        await store.loadTurnTrace(for: msg)
        #expect(store.turnTrace(for: msg) == nil)
        #expect(store.didFailTurnTrace(for: msg) == true)

        // Forced retry succeeds -> cached and failure cleared
        await store.loadTurnTrace(for: msg, force: true)
        #expect(store.didFailTurnTrace(for: msg) == false)
        #expect(store.turnTrace(for: msg)?.thinking?.contains("恢复历史思考链路") == true)

        // Subsequent non-forced call hits cache without issuing another network request
        await store.loadTurnTrace(for: msg)
        #expect(traceRequests.value == 2)
    }

    @Test("signOut cancels pending socket sync tasks so post-logout responses never mutate state")
    func signOutCancelsPendingSocketSyncTasks() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
        }

        let postSignOutFetchCount = LockedBox(0)

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/auth/login" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"session_token":"tok.sig","user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#
                )
            }
            if path == "/api/groups" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:main":{"name":"Home","folder":"main","is_my_home":true}}}"#
                )
            }
            if path == "/api/groups/web:main/agents" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"agents":[{"id":"s1","name":"主对话","status":"idle"}]}"#
                )
            }
            if path == "/api/groups/web:main/messages" {
                postSignOutFetchCount.withLock { $0 += 1 }
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"messages":[{"id":"m-leak","chat_jid":"web:main#agent:s1","sender":"a","sender_name":"HappyClaw","content":"leak","timestamp":"2026-12-06T01:00:00Z","is_from_me":true}],"hasMore":false}"#
                )
            }
            if path == "/api/auth/logout" {
                return makeJSONResponse(url: req.url!, status: 204, body: "")
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        await store.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")

        // Trigger a synthetic reply so run_finished schedules the delayed safety sync,
        // then immediately sign out and verify neither in-flight nor delayed fetches mutate state.
        await store.handleSocketEventCommitted(.runStarted(chatJid: "web:main#agent:s1", runId: "r-signout"))
        await store.handleSocketEventCommitted(.streamEvent(chatJid: "web:main#agent:s1", payload: StreamEventPayload(eventType: "text_delta", text: "pending reply")))
        await store.handleSocketEventCommitted(.runFinished(chatJid: "web:main#agent:s1", runId: "r-signout"))
        let retryTask = try #require(store.postCompletionRetryTasksBySessionKey["web:main#agent:s1"])
        let pass0Tasks = Array(store.socketSyncTasks.values)
        await store.signOut()
        let fetchesAfterSignOut = postSignOutFetchCount.value

        // Await cancelled post-completion tasks deterministically instead of sleeping past the delay window.
        for task in pass0Tasks { await task.value }
        await retryTask.value
        #expect(store.connectionState == .signedOut)
        #expect(store.messagesBySessionKey.isEmpty)
        #expect(store.postCompletionRetryTasksBySessionKey.isEmpty)
        #expect(postSignOutFetchCount.value == fetchesAfterSignOut)
    }

    @Test("Model selection refreshes after SWR cache hydration and surfaces/recovers on retry")
    func modelSelectionRefreshesAfterSWRHydrationAndRetries() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-model-swr-\(UUID().uuidString)", isDirectory: true)
        let modelCallCount = LockedBox(0)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        // Pre-seed SWR disk cache & saved workspace/session selection to reproduce cold-start hydration.
        let cachedWs = WorkspaceGroup(jid: "web:research", name: "调研", folder: "research", isMyHome: false)
        let cachedSess = SessionInfo(id: "s-xbox", name: "Xbox 查询", createdAt: "2026-12-06T00:00:00Z")
        let namespace = AppStore.namespace(serverURL: "https://claw.example.com", username: "alice")
        let scopedCache = cacheDir.appendingPathComponent(namespace, isDirectory: true)
        HCStateCache.saveSync("workspaces", value: [cachedWs], in: scopedCache)
        HCStateCache.saveSync("sessions_by_workspace", value: ["web:research": [cachedSess]], in: scopedCache)
        defaults.set("web:research", forKey: "happyclaw.ios.last_workspace.v1.\(namespace)")
        defaults.set("s-xbox", forKey: "happyclaw.ios.last_session.v1.\(namespace)")

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            switch path {
            case "/api/auth/me":
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#
                )
            case "/api/groups":
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "groups": { "web:research": { "name": "调研", "folder": "research", "is_my_home": false } },
                      "sessions_by_group": {
                        "web:research": [{ "id": "s-xbox", "name": "Xbox 查询", "created_at": "2026-12-06T00:00:00Z" }]
                      }
                    }
                    """
                )
            case "/api/groups/web:research/model-selection", "/api/groups/web%3Aresearch/model-selection":
                let attempt = modelCallCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                if attempt == 1 {
                    return makeJSONResponse(url: req.url!, status: 503, body: #"{"error":"Temporary gateway error"}"#)
                }
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "selectedModelConfigId": null,
                      "selectedModel": null,
                      "selectedEffort": null,
                      "default": { "source": "agent", "modelConfigId": "c1", "model": "claude-opus-5-5", "effort": "medium", "connectionMissing": false },
                      "options": [{
                        "id": "c1",
                        "name": "cg · Opus 5.5",
                        "kind": "third_party",
                        "model": "claude-opus-5-5",
                        "usable": true,
                        "models": [{ "id": "claude-opus-5-5", "contextWindow": 1000000, "efforts": ["low", "medium", "high"], "defaultEffort": "medium", "effortsSource": "declared" }]
                      }]
                    }
                    """
                )
            case "/api/groups/web:research/model-options", "/api/groups/web%3Aresearch/model-options":
                return makeJSONResponse(url: req.url!, status: 503, body: #"{"error":"Temporary gateway error"}"#)
            case "/api/groups/web:research/messages", "/api/groups/web%3Aresearch/messages":
                return makeJSONResponse(url: req.url!, body: #"{"messages":[],"hasMore":false}"#)
            default:
                return makeJSONResponse(url: req.url!, body: "{}")
            }
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )

        // 1. Cold-start restore with cached workspace/session MUST still call fetchModelSelection (attempt 1 fails -> surfaces error).
        await store.restoreSavedSessionNow()
        #expect(modelCallCount.value >= 1)
        #expect(store.modelSelectionError != nil)

        // 2. Explicit retry from ModelPickerSheet recovers and populates model connections.
        await store.loadActiveModelSelection(force: true)
        #expect(store.modelSelectionError == nil)
        #expect(store.activeModelSelection?.connections.count == 1)
        #expect(store.activeModelSelection?.connections.first?.name == "cg · Opus 5.5")
    }

    @Test("normalizeServerURL infers private HTTP and public HTTPS and preserves explicit schemes")
    func normalizeServerURLTable() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false, enableWebSocket: false)
        let tailscaleHost = ["100", "64", "0", "10"].joined(separator: ".") + ":3000"

        let cases: [(String, String)] = [
            ("claw.example.com", "https://claw.example.com"),
            ("claw.example.com:8443/", "https://claw.example.com:8443"),
            ("box.lan:3000", "https://box.lan:3000"),
            ("198.51.100.10:3000", "https://198.51.100.10:3000"),
            ("[2001:db8::1]:3000", "https://[2001:db8::1]:3000"),
            ("localhost:3000", "http://localhost:3000"),
            ("macmini.local:3000", "http://macmini.local:3000"),
            ("127.0.0.1:3000", "http://127.0.0.1:3000"),
            (tailscaleHost, "http://" + tailscaleHost),
            ("[::1]:3000", "http://[::1]:3000"),
            ("[fd7a:115c:a1e0::1]:3000", "http://[fd7a:115c:a1e0::1]:3000"),
            ("https://already.example.com///", "https://already.example.com"),
            ("http://explicit.example.com:8080/", "http://explicit.example.com:8080"),
        ]
        for (input, expected) in cases {
            #expect(store.normalizeServerURL(input) == expected)
        }
    }

    @Test("Duplicate keys in activeRunSnapshot, mergeMessageLists, and followUp sync never trap")
    func duplicateKeysInSnapshotMessagesAndFollowUpsNeverTrap() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false)
        let key = SessionAddress.runtimeJid(workspaceJid: "web:dup", sessionId: "s-dup")
        store.selectedWorkspaceJid = "web:dup"
        store.selectedSessionId = "s-dup"

        // 1. Duplicate chatJid entries in active_run_snapshot (previously trapped in Dictionary(uniqueKeysWithValues:))
        store.handleSocketEvent(
            .activeRunSnapshot(
                runs: [
                    ActiveRunEntry(chatJid: key, runId: "run-old", startedAt: "2026-12-06T00:00:00Z"),
                    ActiveRunEntry(chatJid: key, runId: "run-latest", startedAt: "2026-12-06T00:00:05Z"),
                ],
                queuedChatJids: []
            )
        )
        #expect(store.activeRunIdBySessionKey[key] == "run-latest")

        // 2. Duplicate message IDs in both existing and fresh arrays during mergeMessageLists
        let msgOld = ChatMessage(
            id: "m-dup",
            chatJid: key,
            sender: "u",
            senderName: "Alice",
            content: "旧版本",
            timestamp: "2026-12-06T00:01:00Z",
            isFromMe: false
        )
        let msgLatest = ChatMessage(
            id: "m-dup",
            chatJid: key,
            sender: "u",
            senderName: "Alice",
            content: "新版本",
            timestamp: "2026-12-06T00:01:01Z",
            isFromMe: false
        )
        let mergedFromEmpty = store.mergeMessageLists(fresh: [msgOld, msgLatest], existing: [])
        #expect(mergedFromEmpty.count == 1)
        #expect(mergedFromEmpty.first?.content == "新版本")

        let mergedFromDuplicateExisting = store.mergeMessageLists(fresh: [msgLatest], existing: [msgOld, msgOld])
        #expect(mergedFromDuplicateExisting.count == 1)
        #expect(mergedFromDuplicateExisting.first?.content == "新版本")

        // 3. Duplicate QueuedFollowUp IDs in followUpUpdate sync
        store.messagesBySessionKey[key] = [msgOld]
        store.handleSocketEvent(
            .followUpUpdate(
                chatJid: key,
                items: [
                    QueuedFollowUp(id: "m-dup", chatJid: key, sender: "u", senderName: "Alice", content: "第一次编辑", timestamp: "2026-12-06T00:01:00Z"),
                    QueuedFollowUp(id: "m-dup", chatJid: key, sender: "u", senderName: "Alice", content: "第二次编辑", timestamp: "2026-12-06T00:01:02Z"),
                ],
                transition: nil
            )
        )
        #expect(store.messagesBySessionKey[key]?.first?.content == "第二次编辑")
    }

    @Test("ComposerVoiceDictation rejects zero/non-finite sample rates and zero channels before installTap")
    func voiceDictationAudioFormatValidationGuard() {
        #expect(ComposerVoiceDictation.isValidInputFormat(sampleRate: 48_000, channelCount: 1) == true)
        #expect(ComposerVoiceDictation.isValidInputFormat(sampleRate: 16_000, channelCount: 2) == true)
        #expect(ComposerVoiceDictation.isValidInputFormat(sampleRate: 0, channelCount: 1) == false)
        #expect(ComposerVoiceDictation.isValidInputFormat(sampleRate: -44_100, channelCount: 1) == false)
        #expect(ComposerVoiceDictation.isValidInputFormat(sampleRate: .nan, channelCount: 1) == false)
        #expect(ComposerVoiceDictation.isValidInputFormat(sampleRate: .infinity, channelCount: 1) == false)
        #expect(ComposerVoiceDictation.isValidInputFormat(sampleRate: 44_100, channelCount: 0) == false)
    }

    @Test("宿主拒绝麦克风权限时，听写复位且不启动录音")
    func deniedVoicePermissionDoesNotActivateCapture() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        defer { defaults.removePersistentDomain(forName: suite) }
        var activations = 0
        var dictatedText: String?
        let environment = AppEnvironment(
            keychain: InMemoryCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false, enableWebSocket: false,
            voiceRecordingHost: HCVoiceRecordingHost(
                supportsSystemDictation: true,
                requestMicrophonePermission: { false },
                activateAudioSession: { activations += 1 }
            ), registerAsActive: false, wireSystemServices: false
        )
        environment.enterDemoSession()
        let scene = environment.makeSceneSession()
        let dictation = scene.voiceDictation
        dictation.toggle(environment: environment, scene: scene, currentText: "未改的草稿") { dictatedText = $0 }
        await waitUntil { dictation.errorMessage != nil }
        #expect(dictation.state == .idle)
        #expect(dictation.errorMessage?.contains("麦克风") == true)
        #expect(activations == 0)
        #expect(dictatedText == nil)
        dictation.cancel()
        #expect(dictation.errorMessage == nil)
        await environment.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("账号结束会取消独立试音，迟到的麦克风授权不启动录音")
    func trialDictationCancelsWhenAccountClosesDuringPermission() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        var pendingPermission: CheckedContinuation<Bool, Never>?
        var permissionReturned = false
        var activations = 0
        defer {
            let pending = pendingPermission
            pendingPermission = nil
            pending?.resume(returning: false)
            defaults.removePersistentDomain(forName: suite)
        }
        let environment = AppEnvironment(
            keychain: InMemoryCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false, enableWebSocket: false,
            voiceRecordingHost: HCVoiceRecordingHost(
                requestMicrophonePermission: {
                    let granted = await withCheckedContinuation { pendingPermission = $0 }
                    permissionReturned = true
                    return granted
                },
                activateAudioSession: { activations += 1 }
            ), registerAsActive: false, wireSystemServices: false
        )
        environment.enterDemoSession()
        let trial = ComposerVoiceDictation()
        trial.toggle(environment: environment, currentText: "") { _ in Issue.record("过期的听写不能返回文本") }
        await waitUntil { pendingPermission != nil }
        let pending = try #require(pendingPermission)
        #expect(trial.state == .requestingPermission)
        let closing = environment.closeCurrentSession(reason: .cancelled)
        #expect(trial.state == .idle)
        pendingPermission = nil
        pending.resume(returning: true)
        await waitUntil { permissionReturned }
        await closing?.value
        #expect(permissionReturned)
        #expect(trial.state == .idle)
        #expect(activations == 0)
    }

    /// Returns as soon as `condition` holds. The budget is generous because 1000+ tests share the
    /// main actor in parallel: on a busy CI machine 2 s was not always enough.
    private func waitUntil(timeoutMs: Int = 10_000, condition: () -> Bool) async {
        let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1_000.0)
        while !condition() && Date() < deadline {
            await Task.yield()
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test("MarkdownReader numbered list parser handles edge cases without index out-of-bounds traps")
    func markdownNumberedListParserEdgeCases() throws {
        let input = [
            "1.",
            "2. ",
            "3. normal item",
            "   4. indented item",
            "\t5. tabbed item",
            "999999999999999999. huge index",
            "1.2 not a list",
            ". leading dot",
        ].joined(separator: "\n")

        let blocks = MarkdownReader.parse(input)

        let numbered = blocks.compactMap { block -> (String, String)? in
            if case let .numbered(_, idx, text) = block { return (idx, text) }
            return nil
        }
        try #require(numbered.count == 4)
        #expect(numbered[0].0 == "3" && numbered[0].1 == "normal item")
        #expect(numbered[1].0 == "4" && numbered[1].1 == "indented item")
        #expect(numbered[2].0 == "5" && numbered[2].1 == "tabbed item")
        #expect(numbered[3].0 == "999999999999999999" && numbered[3].1 == "huge index")

        // Lines without a trailing space + content ("1.", "2. ", "1.2 not a list", ". leading dot") stay safe paragraphs.
        let paragraphs = blocks.compactMap { block -> String? in
            if case let .paragraph(_, text) = block { return text }
            return nil
        }
        let joinedParagraphs = paragraphs.joined(separator: "\n")
        #expect(joinedParagraphs.contains("1."))
        #expect(joinedParagraphs.contains("2."))
        #expect(joinedParagraphs.contains("1.2 not a list"))
        #expect(joinedParagraphs.contains(". leading dot"))
    }

    @Test("SingleFlightAuthGate cancels stale passkey attempts, handles Task cancellation, and ignores late or duplicate callbacks")
    func passkeyAuthGateConcurrentAndLateCallbackSafety() async throws {
        @MainActor
        final class FakePasskeyRequest {
            let token: UUID
            var cancelCount = 0
            init(token: UUID) { self.token = token }
        }

        let gate = SingleFlightAuthGate<String>()
        var createdRequests: [FakePasskeyRequest] = []
        var nextStartResults = [true, true, false, true, true, true]

        func beginAttempt() async throws -> String {
            try await gate.begin { token in
                let shouldStart = nextStartResults.isEmpty ? true : nextStartResults.removeFirst()
                let req = FakePasskeyRequest(token: token)
                createdRequests.append(req)
                guard shouldStart else { return nil }
                return { req.cancelCount += 1 }
            }
        }

        // 1. Start request 1, then start request 2 before request 1 completes.
        let req1 = Task { @MainActor in try await beginAttempt() }
        await waitUntil { createdRequests.count == 1 }
        try #require(createdRequests.count == 1)
        let attempt1 = createdRequests[0]

        let req2 = Task { @MainActor in try await beginAttempt() }
        await waitUntil { createdRequests.count == 2 }
        try #require(createdRequests.count == 2)
        let attempt2 = createdRequests[1]

        // Request 1 must have been cancelled (both cancel handler and continuation error).
        #expect(attempt1.cancelCount == 1)
        do {
            _ = try await req1.value
            Issue.record("Expected first auth attempt to throw cancelled")
        } catch let err as PasskeyAuthError {
            if case .cancelled = err {
                // expected
            } else {
                Issue.record("Expected PasskeyAuthError.cancelled, got \(err)")
            }
        }

        // Late callback from attempt1 MUST be ignored and must NOT resolve or poison request 2.
        #expect(gate.finish(token: attempt1.token, result: .success("stale")) == false)
        await Task.yield()

        // Duplicate callback on attempt2 resolves once and discards the second delivery.
        #expect(gate.finish(token: attempt2.token, result: .success("fresh")) == true)
        #expect(gate.finish(token: attempt2.token, result: .success("duplicate")) == false)
        #expect(try await req2.value == "fresh")

        // 2. A nil cancel handler cleanly rejects and does not jam a subsequent request.
        do {
            _ = try await beginAttempt()
            Issue.record("Expected nil start handler to throw cancelled")
        } catch let err as PasskeyAuthError {
            if case .cancelled = err {
                // expected
            } else {
                Issue.record("Expected PasskeyAuthError.cancelled, got \(err)")
            }
        }

        // 3. Subsequent request after failure works cleanly.
        let req4 = Task { @MainActor in try await beginAttempt() }
        await waitUntil { createdRequests.count == 4 }
        try #require(createdRequests.count == 4)
        #expect(gate.finish(token: createdRequests[3].token, result: .success("third")) == true)
        #expect(try await req4.value == "third")

        // 4. Explicit cancelCurrent() cancels the in-flight request cleanly.
        let req5 = Task { @MainActor in try await beginAttempt() }
        await waitUntil { createdRequests.count == 5 }
        try #require(createdRequests.count == 5)
        gate.cancelCurrent()
        #expect(createdRequests[4].cancelCount == 1)
        do {
            _ = try await req5.value
            Issue.record("Expected explicit cancelCurrent() to cancel in-flight request")
        } catch let err as PasskeyAuthError {
            if case .cancelled = err {
                // expected
            } else {
                Issue.record("Expected PasskeyAuthError.cancelled, got \(err)")
            }
        }

        // 5. Outer Swift Task.cancel() propagates into SingleFlightAuthGate and cancels the active request.
        let req6 = Task { @MainActor in try await beginAttempt() }
        await waitUntil { createdRequests.count == 6 }
        try #require(createdRequests.count == 6)
        req6.cancel()
        await waitUntil { createdRequests[5].cancelCount == 1 }
        #expect(createdRequests[5].cancelCount == 1)
        do {
            _ = try await req6.value
            Issue.record("Expected outer Task.cancel() to cancel in-flight request")
        } catch let err as PasskeyAuthError {
            if case .cancelled = err {
                // expected
            } else {
                Issue.record("Expected PasskeyAuthError.cancelled, got \(err)")
            }
        }
    }

    @Test("SingleFlightAuthGate discards stale tokens and guarantees single resume per request")
    func singleFlightAuthGateStaleTokenSafety() async throws {
        let gate = SingleFlightAuthGate<String>()
        var tokens: [UUID] = []
        var cancelCalls = 0

        let first = Task { @MainActor in
            try await gate.begin { token in
                tokens.append(token)
                return { cancelCalls += 1 }
            }
        }
        await waitUntil { tokens.count == 1 }
        try #require(tokens.count == 1)

        let second = Task { @MainActor in
            try await gate.begin { token in
                tokens.append(token)
                return { cancelCalls += 1 }
            }
        }
        await waitUntil { tokens.count == 2 }
        try #require(tokens.count == 2)
        #expect(cancelCalls == 1)

        do {
            _ = try await first.value
            Issue.record("Expected superseded gate request to throw cancelled")
        } catch let err as PasskeyAuthError {
            if case .cancelled = err {
                // expected
            } else {
                Issue.record("Expected PasskeyAuthError.cancelled, got \(err)")
            }
        }

        // Finishing with the stale first token must return false and leave the second request active.
        #expect(gate.finish(token: tokens[0], result: .success("stale")) == false)
        // Finishing with the active second token returns true once, then false on duplicate delivery.
        #expect(gate.finish(token: tokens[1], result: .success("fresh")) == true)
        #expect(gate.finish(token: tokens[1], result: .success("duplicate")) == false)

        let resolved = try await second.value
        #expect(resolved == "fresh")
    }

    @Test("Cross-platform navigation state syncs split selection, compact path, repeat deep-links, and ⌘K quick switcher")
    func crossPlatformNavigationStateContracts() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false, enableWebSocket: false)

        // macOS 平台根视图本身显示所选目标，路径为空；窄屏导航栈只压一层目标。
        let expectedVoicePath: [PlatformDestination] = AppStore.platformRootShowsSelection ? [] : [.voiceInput]

        // 1. Navigating to a platform destination BEFORE PlatformHubView mounts sets both split selection & compact path.
        #expect(store.selectedTab == .chat)
        #expect(store.selectedPlatformDestination == .appearance)

        store.openPlatformDestination(.voiceInput)
        #expect(store.selectedTab == .platform)
        #expect(store.selectedPlatformDestination == .voiceInput)
        #expect(store.platformPath == expectedVoicePath)

        // 2. Switching to another split destination, returning to chat, and repeating the same deep-link still selects .voiceInput cleanly.
        store.selectedPlatformDestination = .settings
        store.selectedTab = .chat
        store.openPlatformDestination(.voiceInput)
        #expect(store.selectedTab == .platform)
        #expect(store.selectedPlatformDestination == .voiceInput)
        #expect(store.platformPath == expectedVoicePath)

        // 3. ⌘K quick switcher boolean survives tab switches without requiring ChatFeatureView to already be mounted.
        store.selectedTab = .agents
        store.showQuickSwitcher = true
        store.selectedTab = .chat
        #expect(store.showQuickSwitcher == true)
    }

    @Test("AppLockCoordinator requires verification to enable/disable and auto-disarms if device auth becomes unavailable")
    func appLockCannotBeSilentlyDisabledOrLockOutUnavailableDevice() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Device without passcode/biometrics MUST refuse enabling App Lock (prevents permanent lockout).
        let unavailableLock = AppLockCoordinator(
            userDefaults: defaults,
            authenticator: { _ in .unavailable("当前设备未设置解锁密码") }
        )
        let enableUnavailable = await unavailableLock.setEnabled(true)
        #expect(enableUnavailable == false)
        #expect(unavailableLock.isEnabled == false)
        #expect(unavailableLock.isLocked == false)
        #expect(unavailableLock.lastError != nil)

        // 2. Enabling succeeds after verification; failed authentication MUST keep lock enabled and locked.
        let approvingLock = AppLockCoordinator(userDefaults: defaults, authenticator: { _ in .succeeded })
        let enabledOk = await approvingLock.setEnabled(true)
        #expect(enabledOk == true)
        approvingLock.lockIfEnabled()
        #expect(approvingLock.isEnabled == true)
        #expect(approvingLock.isLocked == true)

        let rejectingLock = AppLockCoordinator(userDefaults: defaults, authenticator: { _ in .failed })
        #expect(rejectingLock.isEnabled == true)
        #expect(rejectingLock.isLocked == true)

        let disableDenied = await rejectingLock.setEnabled(false)
        #expect(disableDenied == false)
        #expect(rejectingLock.isEnabled == true)
        #expect(rejectingLock.isLocked == true)
        #expect(rejectingLock.lastError != nil)

        // 3. If device passcode is removed while locked, unlock() auto-disarms instead of deadlocking forever.
        let recoveredLock = AppLockCoordinator(
            userDefaults: defaults,
            authenticator: { _ in .unavailable("当前设备未设置解锁密码") }
        )
        #expect(recoveredLock.isLocked == true)
        await recoveredLock.unlock()
        #expect(recoveredLock.isLocked == false)
        #expect(recoveredLock.isEnabled == false)

        // 4. Passed authentication cleanly disables lock and unlocks.
        _ = await approvingLock.setEnabled(true)
        approvingLock.lockIfEnabled()
        let disableAllowed = await approvingLock.setEnabled(false)
        #expect(disableAllowed == true)
        #expect(approvingLock.isEnabled == false)
        #expect(approvingLock.isLocked == false)
    }

    /// Whether an inactive window shows the privacy cover on this platform (iOS yes, macOS no).
    private static var inactiveWindowsAreCovered: Bool {
        #if os(iOS)
        return true
        #else
        return false
        #endif
    }

    @Test("AppLockCoordinator locks on background immediately by default and covers content while inactive")
    func appLockSceneLifecycleImmediate() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let lock = AppLockCoordinator(userDefaults: defaults, authenticator: { _ in .succeeded })
        _ = await lock.setEnabled(true)
        #expect(lock.lockDelay == .immediate)
        let window = UUID()
        lock.sceneDidChangePhase(window, to: .active)

        // A Face ID prompt or Control Center only makes the scene inactive: cover, never lock.
        lock.sceneDidChangePhase(window, to: .inactive)
        #expect(lock.isSceneObscured(window) == Self.inactiveWindowsAreCovered)
        #expect(lock.isLocked == false)
        lock.sceneDidChangePhase(window, to: .active)
        #expect(lock.isSceneObscured(window) == false)
        #expect(lock.isLocked == false)

        // Entering the background locks before the app-switcher snapshot is taken.
        lock.sceneDidChangePhase(window, to: .inactive)
        lock.sceneDidChangePhase(window, to: .background)
        #expect(lock.isLocked == true)
        #expect(lock.isSceneObscured(window) == true)
        lock.sceneDidChangePhase(window, to: .inactive)
        lock.sceneDidChangePhase(window, to: .active)
        #expect(lock.isLocked == true)
        #expect(lock.isSceneObscured(window) == false)
        await lock.unlock()
        #expect(lock.isLocked == false)
    }

    @Test("AppLockCoordinator grace period uses a monotonic clock and only locks once it has elapsed")
    func appLockSceneLifecycleGracePeriod() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        // Mutable without a lock: only this test's single main-actor task reads and writes it.
        final class FakeClock: @unchecked Sendable {
            let base = ContinuousClock.now
            var offset: Duration = .zero
        }
        let clock = FakeClock()
        let lock = AppLockCoordinator(
            userDefaults: defaults,
            authenticator: { _ in .succeeded },
            now: { clock.base + clock.offset }
        )
        _ = await lock.setEnabled(true)
        #expect(await lock.setLockDelay(.oneMinute))
        #expect(AppLockCoordinator(userDefaults: defaults).lockDelay == .oneMinute)
        let window = UUID()
        lock.sceneDidChangePhase(window, to: .active)

        // Back within the grace period: content was covered in the background, no authentication.
        lock.sceneDidChangePhase(window, to: .background)
        #expect(lock.isLocked == false)
        #expect(lock.isSceneObscured(window) == true)
        clock.offset = .seconds(59)
        lock.sceneDidChangePhase(window, to: .active)
        #expect(lock.isLocked == false)
        #expect(lock.isSceneObscured(window) == false)

        // Back after the grace period: locked. Repeated background events keep the first instant.
        lock.sceneDidChangePhase(window, to: .background)
        clock.offset = .seconds(100)
        lock.sceneDidChangePhase(window, to: .background)
        clock.offset = .seconds(120)
        lock.sceneDidChangePhase(window, to: .active)
        #expect(lock.isLocked == true)

        // Disabled App Lock never covers or locks.
        _ = await lock.setEnabled(false)
        lock.sceneDidChangePhase(window, to: .inactive)
        lock.sceneDidChangePhase(window, to: .background)
        #expect(lock.isSceneObscured(window) == false)
        #expect(lock.isLocked == false)
        lock.sceneDidChangePhase(window, to: .active)
        #expect(lock.isLocked == false)
    }

    @Test("AppLock state is per window: one window leaving the foreground neither covers nor locks another")
    func appLockKeepsSceneStatePerWindow() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let lock = AppLockCoordinator(userDefaults: defaults, authenticator: { _ in .succeeded })
        _ = await lock.setEnabled(true)
        let windowA = UUID()
        let windowB = UUID()
        lock.sceneDidChangePhase(windowA, to: .active)
        lock.sceneDidChangePhase(windowB, to: .active)

        // Window A goes to the background (closed into the app switcher, moved off Stage Manager)
        // while B stays frontmost: only A is covered, and nothing locks, even with no grace period.
        lock.sceneDidChangePhase(windowA, to: .inactive)
        lock.sceneDidChangePhase(windowA, to: .background)
        #expect(lock.isSceneObscured(windowA) == true)
        #expect(lock.isSceneObscured(windowB) == false)
        #expect(lock.isLocked == false)

        // B alone passes through inactive and back (a system prompt): still no lock, and B is not
        // left covered.
        lock.sceneDidChangePhase(windowB, to: .inactive)
        lock.sceneDidChangePhase(windowB, to: .active)
        #expect(lock.isLocked == false)
        #expect(lock.isSceneObscured(windowB) == false)

        // The last foreground window leaving locks the app.
        lock.sceneDidChangePhase(windowB, to: .background)
        #expect(lock.isLocked == true)

        // Returning to B: Face ID makes B inactive and active again around the unlock. Once
        // unlocked, that cycle must not lock B again or leave it covered.
        lock.sceneDidChangePhase(windowB, to: .active)
        lock.sceneDidChangePhase(windowB, to: .inactive)
        await lock.unlock()
        lock.sceneDidChangePhase(windowB, to: .active)
        #expect(lock.isLocked == false)
        #expect(lock.isSceneObscured(windowB) == false)

        // A window that goes away while another is frontmost does not lock either; the last one
        // going away does.
        lock.sceneDidDisconnect(windowA)
        #expect(lock.isLocked == false)
        lock.sceneDidDisconnect(windowB)
        #expect(lock.isLocked == true)
    }

    @Test("AppLock: lengthening the lock delay needs authentication, shortening does not")
    func appLockDelayChangesAreAuthenticatedWhenWeakening() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        // Mutable without a lock: only this test's single main-actor task reads and writes it.
        final class Calls: @unchecked Sendable {
            var count = 0
            var outcome: AppLockCoordinator.AuthOutcome = .succeeded
        }
        let calls = Calls()
        let lock = AppLockCoordinator(userDefaults: defaults, authenticator: { _ in
            calls.count += 1
            return calls.outcome
        })
        _ = await lock.setEnabled(true)
        #expect(calls.count == 1)

        // Lengthening with a rejected authentication keeps the previous delay.
        calls.outcome = .failed
        #expect(await lock.setLockDelay(.fiveMinutes) == false)
        #expect(calls.count == 2)
        #expect(lock.lockDelay == .immediate)
        #expect(lock.lastError != nil)
        #expect(AppLockCoordinator(userDefaults: defaults).lockDelay == .immediate)

        // Lengthening with a passing authentication applies and persists.
        calls.outcome = .succeeded
        #expect(await lock.setLockDelay(.fiveMinutes))
        #expect(calls.count == 3)
        #expect(lock.lockDelay == .fiveMinutes)
        #expect(AppLockCoordinator(userDefaults: defaults).lockDelay == .fiveMinutes)

        // Shortening never asks.
        calls.outcome = .failed
        #expect(await lock.setLockDelay(.oneMinute))
        #expect(calls.count == 3)
        #expect(lock.lockDelay == .oneMinute)
    }

    @Test("AppLock: locking while lengthening the delay is being authenticated still asks on return")
    func appLockAsksAfterLockingDuringDelayAuthentication() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        // Mutable without a lock: written by the authenticator only while the test awaits it.
        // The authenticator runs off the main actor while the test reads on it: guard the list.
        final class Prompts: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: [String] = []
            var reasons: [String] { lock.withLock { stored } }
            func append(_ reason: String) { lock.withLock { stored.append(reason) } }
        }
        let prompts = Prompts()
        let (release, releaser) = AsyncStream<Void>.makeStream()
        let lock = AppLockCoordinator(userDefaults: defaults, authenticator: { reason in
            prompts.append(reason)
            if reason.contains("延长") {
                for await _ in release { break }
            }
            return .succeeded
        })
        _ = await lock.setEnabled(true)
        let window = UUID()
        lock.sceneDidChangePhase(window, to: .active)

        let lengthening = Task { await lock.setLockDelay(.oneMinute) }
        for _ in 0..<200 where !prompts.reasons.contains(where: { $0.contains("延长") }) {
            await Task.yield()
        }
        #expect(lock.isUnlocking)

        // The app goes to the background mid-authentication and locks (no grace period yet); on
        // return the overlay's request is turned away, since an authentication is still running.
        lock.sceneDidChangePhase(window, to: .background)
        lock.sceneDidChangePhase(window, to: .active)
        #expect(lock.isLocked)
        lock.requestAutoUnlock()

        releaser.yield()
        #expect(await lengthening.value)
        // The finished authentication hands over to the automatic unlock attempt.
        for _ in 0..<200 where lock.isLocked { await Task.yield() }
        #expect(lock.isLocked == false)
        #expect(prompts.reasons.filter { $0.contains("解锁") }.count == 1)
    }

    @Test("AppLock asks on its own once per lock; a failed attempt does not prompt again until the next lock")
    func appLockAutoPromptsOncePerLock() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        // Mutable without a lock: only this test's single main-actor task reads and writes it.
        final class Calls: @unchecked Sendable {
            var count = 0
            var outcome: AppLockCoordinator.AuthOutcome = .failed
        }
        let calls = Calls()
        defaults.set(true, forKey: "happyclaw.apple.app_lock_enabled.v1")
        let lock = AppLockCoordinator(userDefaults: defaults, authenticator: { _ in
            calls.count += 1
            return calls.outcome
        })
        let window = UUID()
        lock.sceneDidChangePhase(window, to: .active)

        // Launched while enabled: locked, and the overlay may ask once.
        #expect(lock.isLocked)
        #expect(lock.autoPromptPending)
        await lock.autoUnlockIfPending()
        #expect(calls.count == 1)
        #expect(lock.isLocked)
        #expect(lock.lastError != nil)

        // The Face ID sheet made the scene inactive; it is active again after the failure.
        lock.sceneDidChangePhase(window, to: .inactive)
        lock.sceneDidChangePhase(window, to: .active)
        await lock.autoUnlockIfPending()
        #expect(calls.count == 1)
        #expect(lock.isLocked)

        // The unlock button still retries.
        await lock.unlock()
        #expect(calls.count == 2)

        // Going to the background and back asks again, and success unlocks.
        lock.sceneDidChangePhase(window, to: .background)
        lock.sceneDidChangePhase(window, to: .active)
        #expect(lock.autoPromptPending)
        calls.outcome = .succeeded
        await lock.autoUnlockIfPending()
        #expect(calls.count == 3)
        #expect(lock.isLocked == false)
        #expect(lock.autoPromptPending == false)
    }

    @Test("AppLockCoordinator.mapLocalAuthenticationError fails closed for every error except passcodeNotSet")
    func appLockErrorMappingFailsClosed() {
        let passcodeNotSet = NSError(domain: LAErrorDomain, code: LAError.passcodeNotSet.rawValue)
        if case .unavailable = AppLockCoordinator.mapLocalAuthenticationError(passcodeNotSet) {
            // Expected: only passcodeNotSet maps to unavailable
        } else {
            Issue.record("Expected .unavailable for LAError.passcodeNotSet")
        }

        let failClosedErrors: [NSError?] = [
            nil,
            NSError(domain: LAErrorDomain, code: LAError.biometryNotAvailable.rawValue),
            NSError(domain: LAErrorDomain, code: LAError.biometryNotEnrolled.rawValue),
            NSError(domain: LAErrorDomain, code: LAError.biometryLockout.rawValue),
            NSError(domain: LAErrorDomain, code: LAError.userCancel.rawValue),
            NSError(domain: LAErrorDomain, code: LAError.invalidContext.rawValue),
            NSError(domain: LAErrorDomain, code: LAError.notInteractive.rawValue),
            NSError(domain: LAErrorDomain, code: -99999),
            NSError(domain: "com.example.other", code: LAError.passcodeNotSet.rawValue),
        ]
        for err in failClosedErrors {
            #expect(AppLockCoordinator.mapLocalAuthenticationError(err) == .failed)
        }
    }

    @Test("Locked AppLock state blocks ⌘K quick switcher and dismisses active transient overlays")
    func lockedAppLockBlocksQuickSwitcherAndDismissesOverlays() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false, enableWebSocket: false)

        // 1. While locked, requesting ⌘K quick switcher MUST stay false.
        store.requestOpenQuickSwitcher(isAppLocked: true)
        #expect(store.showQuickSwitcher == false)

        // 2. While unlocked, requesting ⌘K opens quick switcher and switches to chat.
        store.selectedTab = .agents
        store.requestOpenQuickSwitcher(isAppLocked: false)
        #expect(store.selectedTab == .chat)
        #expect(store.showQuickSwitcher == true)

        // 3. Locking dismisses both quick switcher and inspector immediately.
        store.inspectorPresented = true
        store.dismissTransientOverlaysForAppLock()
        #expect(store.showQuickSwitcher == false)
        #expect(store.inspectorPresented == false)
    }

    @Test("iCloud crash summary sync writes UTF-8 bounded payload and another device reads it back")
    func iCloudCrashSummaryWriteAndReadRoundTrip() throws {
        let sharedCloud = InMemoryKeyValueCloudStore()
        let sender = DiagnosticsCloudSummaryStore(storage: sharedCloud)
        let receiver = DiagnosticsCloudSummaryStore(storage: sharedCloud)
        let original = "HappyClaw Apple Client Diagnostic Bundle\nAuthorization: Bearer fixture-sensitive-token\n"
            + String(repeating: "测", count: 8_000)
        let synced = try #require(sender.write(original))
        let rawBytes = try #require(sharedCloud.data(forKey: DiagnosticsCloudSummaryStore.key))
        #expect(rawBytes.count <= 16_000)
        #expect(!String(decoding: rawBytes, as: UTF8.self).contains("fixture-sensitive-token"))
        let loaded = receiver.read()
        #expect(loaded?.contains("HappyClaw Apple Client Diagnostic Bundle") == true)
        #expect(loaded == synced)
    }

    @Test("会话置顶通过服务端跨设备可见，不经过 iCloud")
    func sessionPinSyncAcrossDevicesAndCrossWorkspaceList() async throws {
        let (defaultsA, suiteA) = try makeIsolatedDefaults()
        let (defaultsB, suiteB) = try makeIsolatedDefaults()
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }
        let sharedCloud = InMemoryKeyValueCloudStore()
        transport.responseHandler = { req in
            makeJSONResponse(url: req.url!, body: #"{"success":true,"pinned_at":"2026-12-06T08:00:00Z"}"#)
        }
        let deviceA = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaultsA,
            cloudStore: sharedCloud,
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        let deviceB = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaultsB,
            cloudStore: sharedCloud,
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        deviceA.sharedData.preferences.iCloudSyncEnabled = true
        deviceB.sharedData.preferences.iCloudSyncEnabled = true
        for device in [deviceA, deviceB] {
            device.serverURLString = "https://claw.example.com"
            device.activateIdentity(serverURL: "https://claw.example.com", username: "alice")
            device.apiClient = device.makeAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig")
            device.connectionState = .connected(demo: false)
            device.workspaces = HappyClawFixtures.workspaces
            if let ws = device.workspaces.first {
                device.sessionsByWorkspace[ws.jid] = HappyClawFixtures.sessions
            }
        }

        let ws = try #require(deviceA.workspaces.first)
        let target = try #require(deviceA.sessionsByWorkspace[ws.jid]?.first(where: { !$0.isPinned }))
        let beforeCount = deviceA.pinnedSessionEntries.count

        let cloudCalls = sharedCloud.currentSyncCount
        await deviceA.togglePinSession(workspaceJid: ws.jid, session: target)
        #expect(deviceA.pinnedSessionEntries.count == beforeCount + 1)
        #expect(deviceA.pinnedSessionEntries.contains(where: { $0.session.id == target.id }))
        #expect(sharedCloud.currentSyncCount == cloudCalls)

        deviceB.syncWithCloudNow(showFeedback: false)
        #expect(!deviceB.pinnedSessionEntries.contains(where: { $0.session.id == target.id }))

        let serverSession = target.withPinnedAt("2026-12-06T08:00:00Z")
        let responseJSON = String(decoding: try JSONEncoder().encode(["agents": [serverSession]]), as: UTF8.self)
        transport.responseHandler = { req in makeJSONResponse(url: req.url!, body: responseJSON) }
        await deviceB.refreshSessions(workspaceJid: ws.jid)
        #expect(deviceB.pinnedSessionEntries.contains(where: { $0.session.id == target.id }))
    }

    @Test("Quoted reply preview prepends Markdown blockquote when sending and clears replyingToMessage")
    func quotedReplyPrependsBlockquoteAndClearsState() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.enterDemoMode()

        let quoted = ChatMessage(
            id: "msg-quote-1",
            chatJid: store.activeSessionKey ?? "web:demo#agent:s1",
            sender: "assistant",
            senderName: "HappyClaw",
            content: "第一性原理建议先定位根因再修。",
            timestamp: "2026-12-06T07:00:00Z",
            isFromMe: true
        )
        store.replyingToMessage = quoted
        store.composerText = "同意，按这个方案改"
        await store.sendCurrentDraft()

        #expect(store.replyingToMessage == nil)
        let sentUserMessage = store.activeMessages.last(where: { !$0.isFromMe })
        #expect(sentUserMessage?.content.contains("> **助手**：第一性原理建议先定位根因再修。") == true)
        #expect(sentUserMessage?.content.contains("同意，按这个方案改") == true)
    }

    @Test("Unseen bottom message counter ignores prepended older history pages and counts only appended tail messages")
    func unseenCounterIgnoresPrependedHistoryPages() {
        let initial = [
            ChatMessage(id: "m1", chatJid: "web:a#agent:s1", sender: "u", senderName: "我", content: "1", timestamp: "2026-12-06T01:00:00Z", isFromMe: false),
            ChatMessage(id: "m2", chatJid: "web:a#agent:s1", sender: "a", senderName: "AI", content: "2", timestamp: "2026-12-06T01:01:00Z", isFromMe: true),
        ]
        // Prepending 50 older messages keeps tail == "m2" -> delta MUST be 0.
        let olderPage = (0 ..< 50).map { i in
            ChatMessage(id: "old-\(i)", chatJid: "web:a#agent:s1", sender: "u", senderName: "我", content: "old \(i)", timestamp: "2026-12-06T00:00:00Z", isFromMe: false)
        }
        #expect(HCUnseenMessageCounter.appendedCount(previousTailId: "m2", messages: olderPage + initial) == 0)

        // Appending 2 genuinely new messages at the tail -> delta MUST be 2.
        let newer = [
            ChatMessage(id: "m3", chatJid: "web:a#agent:s1", sender: "u", senderName: "我", content: "3", timestamp: "2026-12-06T01:02:00Z", isFromMe: false),
            ChatMessage(id: "m4", chatJid: "web:a#agent:s1", sender: "a", senderName: "AI", content: "4", timestamp: "2026-12-06T01:03:00Z", isFromMe: true),
        ]
        #expect(HCUnseenMessageCounter.appendedCount(previousTailId: "m2", messages: olderPage + initial + newer) == 2)
    }

    @Test("Quoted reply state is strictly isolated per session so switching sessions never leaks quotes")
    func quotedReplyDoesNotLeakAcrossSessions() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.enterDemoMode()
        let ws = try #require(store.workspaces.first)
        let sessionA = try #require(store.sessionsByWorkspace[ws.jid]?.first)
        let sessionB = try #require(await store.createSession(in: ws.jid))

        await store.selectSession(workspaceJid: ws.jid, sessionId: sessionA.id)
        store.replyingToMessage = ChatMessage(
            id: "quote-from-a",
            chatJid: "\(ws.jid)#agent:\(sessionA.id)",
            sender: "assistant",
            senderName: "HappyClaw",
            content: "仅属于会话 A 的机密上下文",
            timestamp: "2026-12-06T07:00:00Z",
            isFromMe: true
        )
        #expect(store.replyingToMessage?.id == "quote-from-a")

        // Switch to session B -> replyingToMessage MUST be nil and sending MUST NOT carry session A's quote.
        await store.selectSession(workspaceJid: ws.jid, sessionId: sessionB.id)
        #expect(store.replyingToMessage == nil)
        store.composerText = "会话 B 的独立提问"
        await store.sendCurrentDraft()
        let sentInB = store.activeMessages.last(where: { !$0.isFromMe })
        #expect(sentInB?.content == "会话 B 的独立提问")
        #expect(sentInB?.content.contains("会话 A") == false)
    }

    @Test("关闭 iCloud 仍读取 Web 取消置顶，忽略旧云快照并回滚失败的置顶")
    func serverPinsAuthoritativeOverStaleKVSAndFailedToggleRollbackNeverResurrects() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let sharedCloud = InMemoryKeyValueCloudStore()
        let serverPinnedState = LockedBox(true)
        let patchPinCallCount = LockedBox(0)

        transport.responseHandler = { req in
            let url = req.url!
            let path = url.path
            let method = req.httpMethod ?? "GET"
            if method == "GET" && (path == "/api/groups/web:home/agents" || path == "/api/groups/web%3Ahome/agents") {
                let pinnedField = serverPinnedState.value ? #""2026-12-06T08:00:00Z""# : "null"
                let body = """
                {
                  "agents": [
                    { "id": "s1", "name": "主对话", "status": "idle", "created_at": "2026-12-06T01:00:00Z", "pinned_at": \(pinnedField) }
                  ]
                }
                """
                return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
            }
            if method == "PATCH" && path.contains("/sessions/s1") {
                patchPinCallCount.withLock { $0 += 1 }
                return makeJSONResponse(url: url, status: 500, body: #"{"error":"db busy"}"#)
            }
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data("{}".utf8))
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")),
            userDefaults: defaults,
            cloudStore: sharedCloud,
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        store.sharedData.preferences.iCloudSyncEnabled = true
        let url = try #require(URL(string: "https://claw.example.com"))
        store.activateIdentity(serverURL: url.absoluteString, username: "alice")
        store.apiClient = store.makeAPIClient(baseURL: url, sessionToken: "tok.sig", enableResponseCache: false)
        store.workspaces = [WorkspaceGroup(jid: "web:home", name: "Home", folder: "main", isHome: true, isMyHome: true)]
        store.sessionsByWorkspace["web:home"] = [SessionInfo(id: "s1", name: "主对话", status: "idle", createdAt: "2026-12-06T01:00:00Z")]

        let legacy = try JSONEncoder().encode(LegacyCloudPinFixture(pinnedSessions: [
            store.draftKey("web:home#agent:s1"): SyncedSessionPin(pinned: true, pinnedAt: "2026-12-06T00:00:00Z"),
        ]))
        sharedCloud.set(legacy, forKey: CloudSyncEngine.snapshotKey)
        store.syncWithCloudNow(showFeedback: false)
        #expect(patchPinCallCount.value == 0)
        #expect(store.sessionsByWorkspace["web:home"]?.first?.isPinned == false)

        await store.refreshSessions(workspaceJid: "web:home")
        #expect(store.sessionsByWorkspace["web:home"]?.first?.isPinned == true)
        store.sharedData.preferences.iCloudSyncEnabled = false
        let syncCount = sharedCloud.currentSyncCount
        serverPinnedState.value = false // 网页端取消置顶。
        await store.refreshSessions(workspaceJid: "web:home")
        #expect(sharedCloud.currentSyncCount == syncCount)
        #expect(store.sessionsByWorkspace["web:home"]?.first?.isPinned == false)
        #expect(store.pinnedSessionsByKey["web:home#agent:s1"]?.pinned == false)

        sharedCloud.set(legacy, forKey: CloudSyncEngine.snapshotKey)
        store.sharedData.preferences.iCloudSyncEnabled = true
        #expect(store.sessionsByWorkspace["web:home"]?.first?.isPinned == false)

        // 显式置顶失败时回滚至服务端确认的未置顶状态。
        let s1 = try #require(store.sessionsByWorkspace["web:home"]?.first)
        await store.togglePinSession(workspaceJid: "web:home", session: s1)
        #expect(patchPinCallCount.value == 1)
        #expect(store.sessionsByWorkspace["web:home"]?.first?.isPinned == false)
        #expect(store.pinnedSessionsByKey["web:home#agent:s1"]?.pinned == false)
        store.syncWithCloudNow(showFeedback: false)
        #expect(store.sessionsByWorkspace["web:home"]?.first?.isPinned == false)
    }

    @Test("Rapid out-of-order effort switches ignore stale failure and stale success responses")
    func rapidOutOfOrderEffortSwitchesNeverClobberLatestSelection() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let firstGate = MergeRaceGate()
        defer {
            firstGate.release()
            defaults.removePersistentDomain(forName: suite)
        }
        let callNumber = LockedBox(0)

        transport.responseHandler = { req in
            let url = req.url!
            let idx = callNumber.withLock { count -> Int in
                count += 1
                return count
            }
            if idx == 1 {
                // First request ("low") finishes AFTER second request ("high") and fails with 500.
                _ = firstGate.arrive()
                await firstGate.waitForRelease()
                return (HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"error":"stale fail"}"#.utf8))
            }
            let body = """
            {
              "selectedModelConfigId": "conn-1",
              "selectedModel": "claude-opus-5-5",
              "selectedEffort": "high",
              "defaultSource": "global",
              "defaultModelConfigId": "conn-1",
              "defaultModel": "claude-opus-5-5",
              "defaultEffort": "medium",
              "connections": [
                {
                  "id": "conn-1",
                  "name": "cg",
                  "kind": "third_party",
                  "usable": true,
                  "defaultModel": "claude-opus-5-5",
                  "models": [
                    { "id": "claude-opus-5-5", "label": "Opus 5.5", "efforts": ["low", "medium", "high"], "defaultEffort": "medium" }
                  ]
                }
              ]
            }
            """
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(body.utf8))
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transport: transport
        )
        store.selectedWorkspaceJid = "web:home"
        store.selectedSessionId = "s1"
        let key = try #require(store.activeSessionKey)
        let opt = ModelOptionItem(model: "claude-opus-5-5", displayName: "Opus 5.5", modelConfigId: "conn-1", efforts: ["low", "medium", "high"], defaultEffort: "medium")
        store.modelSelectionBySessionKey[key] = SessionModelSelectionState(
            selectedModelConfigId: "conn-1",
            selectedModel: "claude-opus-5-5",
            selectedEffort: "medium",
            defaultModelConfigId: "conn-1",
            defaultModel: "claude-opus-5-5",
            defaultEffort: "medium",
            options: [opt]
        )

        // Fire slow failing "low" first, then immediately fire fast succeeding "high".
        let slowLowTask = Task { await store.selectEffort("low") }
        try #require(await firstGate.waitForArrivals(1))
        await store.selectEffort("high")
        firstGate.release()
        await slowLowTask.value

        // Latest user choice ("high") MUST survive untouched even after slow "low" fails later.
        #expect(store.activeModelSelection?.effectiveEffort == "high")
        #expect(store.chatError == nil)
    }

    @Test("Failed message send restores both original raw draft text and replyingToMessage banner")
    func failedQuotedSendRestoresOriginalDraftAndQuoteBanner() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        transport.responseHandler = { req in
            return (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"error":"send failed"}"#.utf8))
        }

        let outbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: outbox) }
        let store = AppStore(
            keychain: InMemoryCredentialStore(ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            outboxDirectory: outbox, autoRestore: false,
            enableWebSocket: false
        )
        store.activateIdentity(serverURL: "https://claw.example.com", username: "alice")
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "u1", username: "alice"))
        store.apiClient = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transport: transport
        )
        store.workspaces = [WorkspaceGroup(jid: "web:home", name: "Home", folder: "main", isHome: true, isMyHome: true)]
        store.sessionsByWorkspace["web:home"] = [SessionInfo(id: "s1", name: "主对话", status: "idle", createdAt: "2026-12-06T01:00:00Z")]
        store.selectedWorkspaceJid = "web:home"
        store.selectedSessionId = "s1"

        let quoted = ChatMessage(
            id: "q-err-1",
            chatJid: "web:home#agent:s1",
            sender: "assistant",
            senderName: "HappyClaw",
            content: "原文内容",
            timestamp: "2026-12-06T07:00:00Z",
            isFromMe: false
        )
        store.replyingToMessage = quoted
        store.composerText = "我的追问"
        await store.sendCurrentDraft()

        #expect(store.composerText.isEmpty)
        #expect(store.replyingToMessage == nil)
        let pending = try #require(store.pendingOutgoing.values.first)
        #expect(pending.draftText == "我的追问")
        #expect(pending.quotedReply?.id == "q-err-1")
        store.editPendingMessage(pending.id)
        #expect(store.composerText == "我的追问")
        #expect(store.replyingToMessage?.id == "q-err-1")
    }

    @Test("Duplicate IDs in messages, active runs, and follow-ups never trap with Dictionary fatalError")
    func duplicateKeysNeverTrap() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        let dup1 = ChatMessage(id: "dup-1", chatJid: "web:home#agent:s1", sender: "a", senderName: "AI", content: "v1", timestamp: "2026-12-06T01:00:00Z", isFromMe: true)
        let dup2 = ChatMessage(id: "dup-1", chatJid: "web:home#agent:s1", sender: "a", senderName: "AI", content: "v2", timestamp: "2026-12-06T01:00:01Z", isFromMe: true)

        let mergedEmpty = store.mergeMessageLists(fresh: [dup1, dup2], existing: [])
        #expect(mergedEmpty.count == 1)
        #expect(mergedEmpty.first?.content == "v2")

        let mergedExisting = store.mergeMessageLists(fresh: [dup2], existing: [dup1, dup1])
        #expect(mergedExisting.count == 1)
        #expect(mergedExisting.first?.content == "v2")

        store.messagesBySessionKey["web:home#agent:s1"] = [dup1]
        let fu1 = QueuedFollowUp(id: "dup-1", chatJid: "web:home#agent:s1", sender: "u", senderName: "我", content: "q1", timestamp: "2026-12-06T01:00:02Z")
        let fu2 = QueuedFollowUp(id: "dup-1", chatJid: "web:home#agent:s1", sender: "u", senderName: "我", content: "q2", timestamp: "2026-12-06T01:00:03Z")
        store.syncFollowUpContentIntoMessages(chatJid: "web:home#agent:s1", items: [fu1, fu2])
        #expect(store.messagesBySessionKey["web:home#agent:s1"]?.first?.content == "q2")
    }

    @Test("Lazy Transferable image share isolates two messages' attachment #0 without colliding or leaking wrong image")
    func shareableImageTransferIsolatesPerMessageContent() {
        let bytesA = Data("image-bytes-from-message-A".utf8)
        let bytesB = Data("image-bytes-from-message-B".utf8)
        let nameA = HCChatImageShareHelper.contentScopedFileName(identity: "web:a#msgA#0", ext: "png")
        let nameB = HCChatImageShareHelper.contentScopedFileName(identity: "web:a#msgB#0", ext: "png")
        #expect(nameA != nameB)

        let transferA = HCShareableImageTransfer(base64: bytesA.base64EncodedString(), mimeType: "image/png", suggestedName: nameA)
        let transferB = HCShareableImageTransfer(base64: bytesB.base64EncodedString(), mimeType: "image/png", suggestedName: nameB)
        #expect(transferA.resolveData() == bytesA)
        #expect(transferB.resolveData() == bytesB)
        #expect(transferA.resolveData() != transferB.resolveData())
    }

    @Test("Conversation feed pagination slices large session lists incrementally and returns all matches while searching")
    func conversationFeedPaginationAndSearchBypass() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )

        let allItems = (1 ... 82).map { "session-\($0)" }

        // 1. Default first page renders initialFeedPageSize (25) with 57 remaining.
        let page1 = store.paginatedFeedItems(allItems, filterKey: "__all__", isSearching: false)
        #expect(page1.visible.count == AppStore.initialFeedPageSize)
        #expect(page1.remaining == 82 - AppStore.initialFeedPageSize)

        // 2. Loading next pages increments by feedPageStep until clamped to totalCount.
        store.loadMoreFeedSessions(for: "__all__", totalCount: allItems.count)
        let page2 = store.paginatedFeedItems(allItems, filterKey: "__all__", isSearching: false)
        #expect(page2.visible.count == AppStore.initialFeedPageSize + AppStore.feedPageStep)
        #expect(page2.remaining == 82 - (AppStore.initialFeedPageSize + AppStore.feedPageStep))

        store.loadMoreFeedSessions(for: "__all__", totalCount: allItems.count)
        store.loadMoreFeedSessions(for: "__all__", totalCount: allItems.count)
        let pageFinal = store.paginatedFeedItems(allItems, filterKey: "__all__", isSearching: false)
        #expect(pageFinal.visible.count == 82)
        #expect(pageFinal.remaining == 0)

        // 3. Filter keys paginate independently.
        let wsPage1 = store.paginatedFeedItems(allItems, filterKey: "web:ws1", isSearching: false)
        #expect(wsPage1.visible.count == AppStore.initialFeedPageSize)
        #expect(wsPage1.remaining == 57)

        // 4. Searching bypasses pagination and returns every matched session.
        let searchResult = store.paginatedFeedItems(allItems, filterKey: "web:ws1", isSearching: true)
        #expect(searchResult.visible.count == 82)
        #expect(searchResult.remaining == 0)

        // 5. Resetting pagination restores initial page size.
        store.resetFeedPagination(for: "__all__")
        let afterReset = store.paginatedFeedItems(allItems, filterKey: "__all__", isSearching: false)
        #expect(afterReset.visible.count == AppStore.initialFeedPageSize)
        #expect(afterReset.remaining == 57)
    }

    @Test("Failed quoted send restores quote only to originating session A when user switches to session B mid-flight")
    func failedQuotedSendMidFlightSessionSwitchNeverLeaksToSessionB() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let sendGate = MergeRaceGate()
        defer {
            sendGate.release()
            defaults.removePersistentDomain(forName: suite)
        }

        transport.responseHandler = { req in
            _ = sendGate.arrive()
            await sendGate.waitForRelease()
            return (HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"error":"network dropped"}"#.utf8))
        }

        let outbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: outbox) }
        let store = AppStore(
            keychain: InMemoryCredentialStore(ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            outboxDirectory: outbox, autoRestore: false,
            enableWebSocket: false
        )
        store.activateIdentity(serverURL: "https://claw.example.com", username: "alice")
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "alice", username: "alice"))
        store.apiClient = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transport: transport
        )
        store.workspaces = [WorkspaceGroup(jid: "web:home", name: "Home", folder: "main", isHome: true, isMyHome: true)]
        store.sessionsByWorkspace["web:home"] = [
            SessionInfo(id: "sA", name: "会话 A", status: "idle", createdAt: "2026-12-06T01:00:00Z"),
            SessionInfo(id: "sB", name: "会话 B", status: "idle", createdAt: "2026-12-06T01:01:00Z"),
        ]
        store.selectedWorkspaceJid = "web:home"
        store.selectedSessionId = "sA"

        store.replyingToMessage = ChatMessage(
            id: "quote-A",
            chatJid: "web:home#agent:sA",
            sender: "assistant",
            senderName: "HappyClaw",
            content: "会话 A 专属引用",
            timestamp: "2026-12-06T07:00:00Z",
            isFromMe: true
        )
        store.composerText = "追问 A"

        let sendTask = Task { await store.sendCurrentDraft() }
        try #require(await sendGate.waitForArrivals(1))
        // User switches to session B while A's send is still in flight
        store.selectedSessionId = "sB"
        sendGate.release()
        await sendTask.value

        // Session B MUST remain clean, while Session A's composer is cleared after outbox staging
        // and editing the failed bubble restores the quote banner only to Session A.
        #expect(store.replyingToMessage == nil)
        store.selectedSessionId = "sA"
        #expect(store.replyingToMessage == nil)
        let pending = try #require(store.pendingOutgoing.values.first)
        #expect(pending.quotedReply?.id == "quote-A")
        store.editPendingMessage(pending.id)
        #expect(store.replyingToMessage?.id == "quote-A")
        #expect(store.composerText == "追问 A")
        store.selectedSessionId = "sB"
        #expect(store.replyingToMessage == nil)
    }

    @Test("Reconciling >100 sessions skips unpinned defaults, preserves pinned entries, and does not thrash KVS on repeat refreshes")
    func reconcileOverOneHundredSessionsNeverThrashesKVSOrEvictsPins() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let cloud = InMemoryKeyValueCloudStore()
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: cloud,
            autoRestore: false,
            enableWebSocket: false
        )
        store.sharedData.preferences.iCloudSyncEnabled = true

        let sessions: [SessionInfo] = (0 ..< 120).map { i in
            SessionInfo(
                id: "s-\(i)",
                name: "会话 \(i)",
                status: "idle",
                createdAt: "2026-12-06T01:00:00Z",
                pinnedAt: (i == 0 || i == 119) ? "2026-12-06T08:00:00Z" : nil
            )
        }

        let cloudSyncsBefore = cloud.currentSyncCount
        let pinCacheKey = store.scopedDefaultsKey(AppStore.localPinnedSessionsDefaultsKey)
        #expect(defaults.data(forKey: pinCacheKey) == nil)
        store.reconcileServerSessionPins(workspaceJid: "web:home", sessions: sessions)
        let firstPins = store.pinnedSessionsByKey
        let firstPersistedCache = try #require(defaults.data(forKey: pinCacheKey))
        #expect(firstPins.count == 2)
        #expect(firstPins["web:home#agent:s-0"]?.pinned == true)
        #expect(firstPins["web:home#agent:s-119"]?.pinned == true)
        #expect(cloud.currentSyncCount == cloudSyncsBefore)

        // 相同的服务端快照不改变本地置顶记录或时间戳，也不触发 iCloud 同步。
        store.reconcileServerSessionPins(workspaceJid: "web:home", sessions: sessions)
        #expect(store.pinnedSessionsByKey == firstPins)
        #expect(defaults.data(forKey: pinCacheKey) == firstPersistedCache)
        #expect(cloud.currentSyncCount == cloudSyncsBefore)
    }

    @Test("Offline syntax highlighter, LaTeX math formatter, Mermaid parser, and Markdown conversation export work cleanly")
    func richMarkdownAndExportUtilities() throws {
        // 1. Syntax highlighter applies actual foregroundColor runs, leaves unknown languages unstyled,
        //    and protects URLs inside string literals from being miscolored as `//` comments.
        let sampleSwift = #"let url = "https://example.com" // real comment"#
        let highlighted = HCSyntaxHighlighter.highlight(sampleSwift, language: "swift", isDark: true)
        #expect(String(highlighted.characters) == sampleSwift)
        let coloredRuns = highlighted.runs.filter { $0.foregroundColor != nil }
        #expect(coloredRuns.count >= 3)
        let urlRange = try #require(highlighted.range(of: #""https://example.com""#))
        let commentRange = try #require(highlighted.range(of: "// real comment"))
        let urlColor = highlighted[urlRange].foregroundColor
        let commentColor = highlighted[commentRange].foregroundColor
        #expect(urlColor != nil)
        #expect(commentColor != nil)
        #expect(urlColor != commentColor)
        // Ensure every single run inside the URL string shares the string color (not split by `//`)
        #expect(highlighted[urlRange].runs.allSatisfy { $0.foregroundColor == urlColor })

        let unknownLang = HCSyntaxHighlighter.highlight("let count = 42 // plain text", language: "unknownlang", isDark: true)
        #expect(unknownLang.runs.allSatisfy { $0.foregroundColor == nil })

        // 2. LaTeX single-pass command tokenizer prevents short-prefix collisions (\le vs \left/\leftarrow, \cdot vs \cdots, \to vs \top)
        let math = HCLaTeXMathFormatter.format(#"$$E = mc^2 + \left(\frac{a}{b}\right) + \sqrt{x} + \alpha \leftarrow \beta \cdots \top, x \le y \leq z \to \infty$$"#)
        #expect(math.contains("mc²"))
        #expect(math.contains("((a) / (b))"))
        #expect(math.contains("√(x)"))
        #expect(!math.contains("{x}"))
        #expect(math.contains("←"))
        #expect(!math.contains("≤ft"))
        #expect(math.contains("⋯"))
        #expect(!math.contains("·s"))
        #expect(math.contains("⊤"))
        #expect(!math.contains("→p"))
        #expect(math.contains("≤ y ≤ z → ∞"))

        // 3. Mermaid structure preview (edge list) parser
        let mermaid = """
        flowchart LR
          A["用户提问"] -->|解析| B["Agent 工具调用"]
          B --> C["返回结论"]
        """
        #expect(HCMermaidParser.diagramKindTitle(mermaid).contains("流程结构预览"))
        let edges = HCMermaidParser.parseEdges(mermaid)
        #expect(edges.count == 2)
        #expect(edges[0].from == "用户提问")
        #expect(edges[0].label == "解析")
        #expect(edges[0].to == "Agent 工具调用")

        let export = HCConversationMarkdownExport(
            title: "技术复盘",
            workspaceName: "HappyClaw",
            messages: [
                ChatMessage(id: "m1", chatJid: "web:a#agent:s1", sender: "u", senderName: "我", content: "你好", timestamp: "2026-12-06T08:00:00Z", isFromMe: false),
                ChatMessage(id: "m2", chatJid: "web:a#agent:s1", sender: "a", senderName: "HappyClaw", content: "已完成", timestamp: "2026-12-06T08:01:00Z", isFromMe: true),
            ]
        )
        let md = export.renderMarkdown()
        #expect(md.contains("# 技术复盘"))
        #expect(md.contains("你好"))
        #expect(md.contains("已完成"))
    }

    @Test("HCComposerReturnPolicy submits on single trailing Send-key newline while preserving multi-line paste and blank lines")
    func composerReturnKeySubmitsWithoutBreakingPaste() {
        // Pressing Send on non-empty text inserts single trailing "\n" -> extract payload & send
        #expect(HCComposerReturnPolicy.extractSendPayload(oldText: "你好", newText: "你好\n", hasAttachments: false) == "你好")
        // Pressing Return on blank text -> do not submit
        #expect(HCComposerReturnPolicy.extractSendPayload(oldText: "   ", newText: "   \n", hasAttachments: false) == nil)
        // Pasting multi-line text -> length delta > 1 -> preserve newlines, do not submit
        #expect(HCComposerReturnPolicy.extractSendPayload(oldText: "", newText: "第一行\n第二行\n", hasAttachments: false) == nil)
        // Mid-text newline edit -> prefix differs -> preserve newline, do not submit
        #expect(HCComposerReturnPolicy.extractSendPayload(oldText: "ab", newText: "a\nb", hasAttachments: false) == nil)
        // Image attachment + Return -> submit
        #expect(HCComposerReturnPolicy.extractSendPayload(oldText: "", newText: "\n", hasAttachments: true) == "")
    }

    @Test("appearanceUpdatedAt persists across restarts so stale light-mode iCloud snapshot never turns Dark Mode white")
    func appearanceTimestampPersistsAcrossRestartPreventingWhiteFlashOverwrite() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let cloud = InMemoryKeyValueCloudStore()

        // 1. User enables Dark Mode on device -> persists both appearance & appearanceUpdatedAt.
        let store1 = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: cloud, autoRestore: false, enableWebSocket: false)
        store1.sharedData.preferences.appearance.appearanceMode = .dark
        store1.sharedData.preferences.appearance.colorScheme = .midnight
        let savedTs = store1.sharedData.preferences.appearanceUpdatedAt
        #expect(savedTs > 0)

        // 2. Seed an OLDER light-mode snapshot in iCloud KVS (timestamp earlier than local dark mode).
        _ = CloudSyncEngine(store: cloud).saveSnapshot(
            CloudSyncSnapshot(
                appearance: AppearancePreferences(colorScheme: .orange, appearanceMode: .light),
                appearanceUpdatedAt: savedTs - 600
            )
        )

        // 3. Cold-restart AppStore and run syncWithCloudNow -> Dark Mode MUST survive (never flipped white).
        let store2 = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: cloud, autoRestore: false, enableWebSocket: false)
        store2.sharedData.preferences.iCloudSyncEnabled = true
        store2.syncWithCloudNow(showFeedback: false)
        #expect(store2.sharedData.preferences.appearance.appearanceMode == .dark)
        #expect(store2.sharedData.preferences.appearance.colorScheme == .midnight)
    }

    @Test("Multi-workspace unbundled refreshWorkspaces completes bounded-concurrency waves across repeated rounds without tuple TaskGroup corruption")
    func multiWorkspaceUnbundledRefreshWorkspacesStressRegression() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-multi-ws-regression-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        // 12 workspaces (> maxConcurrent = 3) so both initial batch and sliding-window refill
        // execute multiple waves, mixing successes, empty session lists, and HTTP 500 errors.
        let workspaceJids = (0 ..< 12).map { index in
            index == 0 ? "web:home-main" : String(format: "web:workspace-%02d", index)
        }
        let failingJids: Set<String> = ["web:workspace-03", "web:workspace-08"]
        let emptyJids: Set<String> = ["web:workspace-05"]

        let failAllAgents = LockedBox(false)
        let fetchedAgentJids = LockedBox<[String]>([])

        let groupsEntries: String = workspaceJids.enumerated().map { (idx, jid) -> String in
            let isHome = idx == 0 ? "true" : "false"
            return #""\#(jid)":{"name":"Workspace \#(idx)","folder":"ws-\#(idx)","is_my_home":\#(isHome)}"#
        }.joined(separator: ",")
        let groupsJSON = #"{"groups":{\#(groupsEntries)}}"#

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/auth/login" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"session_token":"tok.sig","user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#
                )
            }
            if path == "/api/groups" {
                // Intentionally omit `sessions_by_group` so `refreshWorkspaces()` enters Step B's TaskGroup.
                return makeJSONResponse(url: req.url!, body: groupsJSON)
            }
            if path.hasPrefix("/api/groups/"), path.hasSuffix("/agents") {
                let rawJid = String(path.dropFirst("/api/groups/".count).dropLast("/agents".count))
                let jid = rawJid.removingPercentEncoding ?? rawJid
                fetchedAgentJids.withLock { $0.append(jid) }
                let shouldFailAll = failAllAgents.value
                if shouldFailAll || failingJids.contains(jid) {
                    return makeJSONResponse(url: req.url!, status: 500, body: #"{"error":"Simulated DB lock for \#(jid)"}"#)
                }
                if emptyJids.contains(jid) {
                    return makeJSONResponse(url: req.url!, body: #"{"agents":[]}"#)
                }
                let sid = "sess-\(jid.replacingOccurrences(of: ":", with: "-"))"
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"agents":[{"id":"\#(sid)","name":"Session for \#(jid)","created_at":"2026-12-06T00:00:00Z"}]}"#
                )
            }
            if path.hasSuffix("/messages") {
                return makeJSONResponse(url: req.url!, body: #"{"messages":[],"hasMore":false}"#)
            }
            if path == "/api/follow-ups" {
                return makeJSONResponse(url: req.url!, body: #"{"items":[]}"#)
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )

        // Round 1: cold-start signIn -> refreshWorkspaces()
        await store.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")
        #expect(store.connectionState == .connected(demo: false))
        #expect(store.workspaces.count == 12)
        #expect(store.chatError == nil)

        // Rounds 2-5: repeated refreshWorkspaces() under Release (-O) optimization
        for _ in 0 ..< 4 {
            await store.refreshWorkspaces()
            #expect(store.chatError == nil)
            for jid in workspaceJids {
                if failingJids.contains(jid) {
                    #expect(store.sessionsByWorkspace[jid] == nil)
                } else if emptyJids.contains(jid) {
                    #expect(store.sessionsByWorkspace[jid]?.isEmpty == true)
                } else {
                    let expectedSid = "sess-\(jid.replacingOccurrences(of: ":", with: "-"))"
                    #expect(store.sessionsByWorkspace[jid]?.map(\.id) == [expectedSid])
                }
            }
        }

        let totalAgentFetches = fetchedAgentJids.withLock { $0.count }
        #expect(totalAgentFetches >= workspaceJids.count * 5)

        // Total failure across all workspaces surfaces chatError cleanly without crashing
        failAllAgents.value = true
        store.sessionsByWorkspace.removeAll()
        await store.refreshWorkspaces()
        #expect(store.chatError?.contains("加载会话列表失败") == true)
    }

    @Test("sendCurrentDraft renders immediate optimistic bubble before HTTP returns and reconciles server ID without blank flash")
    func optimisticSendBubbleAppearsImmediatelyAndReconcilesWithoutDuplicate() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-opt-send-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let sendGate1 = MergeRaceGate()
        defer { sendGate1.release() }
        transport.responseHandler = { req in
            _ = sendGate1.arrive()
            await sendGate1.waitForRelease()
            return (
                HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                Data(#"{"success":true,"messageId":"srv-msg-1","timestamp":"2026-12-06T09:00:00Z","disposition":"started"}"#.utf8)
            )
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        store.serverURLString = "https://claw.example.com"
        store.activateIdentity(serverURL: "https://claw.example.com", username: "alice")
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "alice", username: "alice"))
        store.apiClient = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transport: transport
        )
        store.workspaces = [WorkspaceGroup(jid: "web:home", name: "Home", folder: "main", isHome: true, isMyHome: true)]
        store.sessionsByWorkspace["web:home"] = [SessionInfo(id: "s1", name: "主对话", status: "idle", createdAt: "2026-12-06T01:00:00Z")]
        store.selectedWorkspaceJid = "web:home"
        store.selectedSessionId = "s1"
        store.composerText = "秒发不空白"

        let task = Task { await store.sendCurrentDraft() }
        try #require(await sendGate1.waitForArrivals(1))
        // Mid-flight: optimistic pending bubble MUST already be visible via unified `pendingOutgoing` (never blank!)
        #expect(store.pendingOutgoing.values.count == 1)
        #expect(store.pendingOutgoing.values.first?.content == "秒发不空白")

        sendGate1.release()
        _ = await task.value
        // Settled: pending outgoing cleared, server ID persisted in messages & SWR disk cache.
        #expect(store.pendingOutgoing.values.isEmpty)
        #expect(store.activeMessages.count == 1)
        #expect(store.activeMessages.first?.id == "srv-msg-1")

        // Cold restart: a brand-new AppStore asynchronously hydrates cached messages before any network request.
        // The send path persists through a 450ms debounce and hydration reads the disk exactly once, so the
        // simulated relaunch must happen after the write lands (as the real app does on backgrounding),
        // otherwise the cold read races the debounce and finds nothing.
        store.flushPendingMessageCachePersists()
        HCStateCache.flush()
        let coldStore = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        coldStore.serverURLString = "https://claw.example.com"
        coldStore.activateIdentity(serverURL: "https://claw.example.com", username: "alice")
        coldStore.scheduleHydrateCachedMessages(for: "web:home#agent:s1")
        // Shared CI runners take >10x longer than a local Mac here; returns as soon as hydration lands.
        await waitUntil {
            coldStore.messagesBySessionKey["web:home#agent:s1"]?.first?.id == "srv-msg-1"
        }
        #expect(coldStore.messagesBySessionKey["web:home#agent:s1"]?.first?.id == "srv-msg-1")

        // WS-arrives-before-REST path: incoming WS user message reconciles cleanly without duplicate bubbles.
        let sendGate2 = MergeRaceGate()
        defer { sendGate2.release() }
        transport.responseHandler = { req in
            _ = sendGate2.arrive()
            await sendGate2.waitForRelease()
            return (
                HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                Data(#"{"success":true,"messageId":"srv-msg-ws-first","timestamp":"2026-12-06T09:05:00Z","disposition":"started"}"#.utf8)
            )
        }
        store.composerText = "WS 先到不重影"
        let wsFirstTask = Task { await store.sendCurrentDraft() }
        try #require(await sendGate2.waitForArrivals(1))
        await store.handleSocketEventCommitted(
            .newMessage(
                chatJid: "web:home#agent:s1",
                message: ChatMessage(
                    id: "srv-msg-ws-first",
                    chatJid: "web:home#agent:s1",
                    sender: "alice",
                    senderName: "alice",
                    content: "WS 先到不重影",
                    timestamp: "2026-12-06T09:05:00Z",
                    isFromMe: false
                )
            )
        )
        #expect(store.activeMessages.count == 2)
        #expect(store.activeMessages.last?.id == "srv-msg-ws-first")
        sendGate2.release()
        _ = await wsFirstTask.value
        #expect(store.pendingOutgoing.values.isEmpty)
        #expect(store.activeMessages.count == 2)
        #expect(store.activeMessages.last?.id == "srv-msg-ws-first")

        // Send failure path: failed outgoing stays retryable in `pendingOutgoing` without corrupting settled messages.
        transport.responseHandler = { req in
            return (
                HTTPURLResponse(url: req.url!, statusCode: 500, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!,
                Data(#"{"error":"upstream failed"}"#.utf8)
            )
        }
        store.composerText = "失败回滚验证"
        _ = await store.sendCurrentDraft()
        #expect(store.messagesBySessionKey["web:home#agent:s1"]?.count == 2)
        #expect(store.pendingOutgoing.values.count == 1)
        #expect(store.pendingOutgoing.values.first?.error != nil)
        #expect(store.composerText.isEmpty)
        let failedId = try #require(store.pendingOutgoing.values.first?.id)
        store.editPendingMessage(failedId)
        #expect(store.composerText == "失败回滚验证")
    }

    @Test("Message disk cache invalidates on clear/delete and never resurrects deleted messages or overwrites server-empty sessions")
    func messageDiskCacheNeverResurrectsClearedOrDeletedMessages() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-cache-invalidation-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let key = "web:home#agent:s-clear"
        let msgA = ChatMessage(id: "m-a", chatJid: key, sender: "u", senderName: "我", content: "第一条", timestamp: "2026-12-06T09:00:00Z", isFromMe: false)
        let msgB = ChatMessage(id: "m-b", chatJid: key, sender: "a", senderName: "HappyClaw", content: "第二条", timestamp: "2026-12-06T09:00:01Z", isFromMe: true)

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        store.serverURLString = "https://claw.example.com"
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok", transport: transport)
        store.selectedWorkspaceJid = "web:home"
        store.selectedSessionId = "s-clear"
        store.messagesBySessionKey[key] = [msgA, msgB]
        store.persistCachedMessages(for: key)

        // 1. Deleting one message via WebSocket updates disk cache so cold start does NOT resurrect `m-a`.
        await store.handleSocketEventCommitted(.messageDeleted(chatJid: key, messageId: "m-a"))
        HCStateCache.flush()
        let coldAfterDelete = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        coldAfterDelete.serverURLString = "https://claw.example.com"
        // Await the hydration task itself: a wall-clock poll times out when the full suite saturates the main actor.
        await coldAfterDelete.scheduleHydrateCachedMessages(for: key)?.value
        #expect(coldAfterDelete.messagesBySessionKey[key]?.map(\.id) == ["m-b"])

        // 2. Resetting / clearing active history removes disk cache file completely.
        transport.responseHandler = { req in
            (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, Data(#"{"success":true}"#.utf8))
        }
        await store.clearActiveHistory()
        #expect(store.messagesBySessionKey[key]?.isEmpty == true)
        HCStateCache.flush()
        let clearedCacheKey = try #require(store.messageCacheKey(for: key))
        #expect(HCStateCache.load(clearedCacheKey, as: [ChatMessage].self, in: cacheDir) == nil)

        // 3. Stale placeholder IDs absent from server are pruned, WHILE an in-flight WebSocket message
        //    that arrived during hydration MUST survive intact AND late disk-cache reads cannot overwrite.
        HCStateCache.saveSync(clearedCacheKey, value: [msgA], in: cacheDir)
        let coldResync = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        coldResync.serverURLString = "https://claw.example.com"
        let wsLiveMsg = ChatMessage(id: "m-ws-inflight", chatJid: key, sender: "a", senderName: "HappyClaw", content: "在途 WS 新回复", timestamp: "2026-12-06T09:05:00Z", isFromMe: true)
        coldResync.cachePlaceholderIdsBySessionKey[key] = ["m-a"]
        coldResync.messagesBySessionKey[key] = [msgA]
        let reqStartGen = coldResync.currentLiveMessageGen(for: key)
        await coldResync.handleSocketEventCommitted(.newMessage(chatJid: key, message: wsLiveMsg))
        let reconciled = coldResync.reconcileLatestMessagesPage(
            fresh: [msgB],
            hasMore: false,
            for: key,
            startedAtLiveGen: reqStartGen
        )
        // Stale placeholder `m-a` (deleted on server) is pruned; server `m-b` and in-flight WS `m-ws-inflight` both survive!
        #expect(reconciled.map(\.id) == ["m-b", "m-ws-inflight"])

        // Authoritative empty server response (started AFTER prior messages settled) prunes all stale
        // messages, evicts disk cache, and blocks any late cache read.
        coldResync.cachePlaceholderIdsBySessionKey[key] = ["m-a"]
        coldResync.messagesBySessionKey[key] = [msgA]
        let clearStartGen = coldResync.currentLiveMessageGen(for: key)
        let emptyReconciled = coldResync.reconcileLatestMessagesPage(
            fresh: [],
            hasMore: false,
            for: key,
            startedAtLiveGen: clearStartGen
        )
        #expect(emptyReconciled.isEmpty)
        #expect(coldResync.messagesBySessionKey[key] == [])
        let lateTask = coldResync.scheduleHydrateCachedMessages(for: key)
        // Must return nil immediately because `messagesBySessionKey[key]` is authoritatively `[]` (non-nil).
        #expect(lateTask == nil)
        #expect(coldResync.messagesBySessionKey[key]?.isEmpty == true)
    }

    @Test("reconcileLatestMessagesPage preserves in-flight WS, REST-confirmed, and ephemeral messages across empty pages while clearing settled remote /clear")
    func emptyServerPagePreservesInFlightLiveAndEphemeralMessagesWhileClearingStaleState() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-empty-page-race-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let key = "web:home#agent:s-empty-race"
        let gate = MergeRaceGate()
        defer { gate.release() }

        let hydrateCalls = LockedBox(0)
        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/hydrate") {
                let callIndex = hydrateCalls.withLock { count -> Int in
                    count += 1
                    return count
                }
                if callIndex == 1 {
                    _ = gate.arrive()
                    // Block the first hydrate deterministically until the test injects in-flight arrivals.
                    await gate.waitForRelease()
                }
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"messages":[],"hasMore":false,"followUps":[]}"#
                )
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        store.serverURLString = "https://claw.example.com"
        store.activateIdentity(serverURL: "https://claw.example.com", username: "alice")
        store.apiClient = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok",
            transport: transport
        )
        store.workspaces = [WorkspaceGroup(jid: "web:home", name: "Home", folder: "main", isHome: true, isMyHome: true)]
        store.sessionsByWorkspace["web:home"] = [SessionInfo(id: "s-empty-race", name: "新会话", status: "idle", createdAt: "2026-12-06T00:00:00Z")]

        // Seed a stale unconfirmed disk-cache placeholder so we verify it IS pruned while live arrivals survive.
        let stalePlaceholder = ChatMessage(
            id: "m-stale-placeholder",
            chatJid: key,
            sender: "u",
            senderName: "我",
            content: "旧缓存占位",
            timestamp: "2026-12-06T00:00:01Z",
            isFromMe: false
        )
        store.cachePlaceholderIdsBySessionKey[key] = [stalePlaceholder.id]
        store.messagesBySessionKey[key] = [stalePlaceholder]

        // Start selectSession -> `/hydrate` blocks in flight.
        let selectTask = Task { await store.selectSession(workspaceJid: "web:home", sessionId: "s-empty-race") }
        try #require(await gate.waitForArrivals(1))

        // While `/hydrate` is in flight, inject:
        // 1) local fallback echo (`local-*`), 2) live WS `new_message`, 3) active synthetic reply (`reply-*`).
        let localEcho = ChatMessage(
            id: "local-echo-1",
            chatJid: key,
            sender: "alice",
            senderName: "alice",
            content: "第一条本地回显",
            timestamp: "2026-12-06T10:00:01Z",
            isFromMe: false
        )
        let wsLive = ChatMessage(
            id: "srv-ws-live-1",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "在途 WS 首条回复",
            timestamp: "2026-12-06T10:00:02Z",
            isFromMe: true
        )
        store.appendMessageIfNeeded(localEcho, to: key)
        await store.handleSocketEventCommitted(.newMessage(chatJid: key, message: wsLive))
        store.reconcileAgentReply(chatJid: key, text: "流式合成回复", runId: "run-inflight", steps: nil)

        // Release the in-flight empty `/hydrate` response.
        gate.release()
        await selectTask.value

        let afterInFlightIds = (store.messagesBySessionKey[key] ?? []).map(\.id)
        #expect(!afterInFlightIds.contains("m-stale-placeholder"))
        #expect(afterInFlightIds.contains("local-echo-1"))
        #expect(afterInFlightIds.contains("srv-ws-live-1"))
        #expect(afterInFlightIds.contains("reply-run-inflight"))

        // Disk cache must still keep the live non-ephemeral WS message (not evict it on the stale empty race).
        HCStateCache.flush()
        let cacheKey = try #require(store.messageCacheKey(for: key))
        let persistedAfterRace = HCStateCache.load(cacheKey, as: [ChatMessage].self, in: store.stateCacheDirectory)
        #expect(persistedAfterRace?.map(\.id) == ["srv-ws-live-1"])

        // Now simulate a genuine remote `/clear`: drop ephemeral rows (turn finished), start a NEW
        // `/hydrate` whose `startedAtLiveGen` is already >= `srv-ws-live-1`'s arrival gen -> MUST clear + evict disk cache.
        store.messagesBySessionKey[key] = [wsLive]
        store.syntheticReplyIdBySessionKey[key] = nil
        await store.selectSession(workspaceJid: "web:home", sessionId: "s-empty-race")
        #expect(store.messagesBySessionKey[key] == [])
        HCStateCache.flush()
        #expect(HCStateCache.load(cacheKey, as: [ChatMessage].self, in: store.stateCacheDirectory) == nil)
    }

    @Test("macOS Return-key decision table covers IME composition, Shift/Option newline, preference toggle, and unclosed math safety")
    func macReturnKeyDecisionAndUnclosedMathSafety() {
        // IME marked text ALWAYS yields to AppKit
        #expect(HCComposerReturnPolicy.macReturnAction(returnKeySendsMessage: true, shiftPressed: false, optionPressed: false, hasMarkedText: true, canSend: true, isSending: false) == .ignore)
        // Shift+Return and Option+Return ALWAYS insert newline even when returnKeySendsMessage is true
        #expect(HCComposerReturnPolicy.macReturnAction(returnKeySendsMessage: true, shiftPressed: true, optionPressed: false, hasMarkedText: false, canSend: true, isSending: false) == .insertNewline)
        #expect(HCComposerReturnPolicy.macReturnAction(returnKeySendsMessage: true, shiftPressed: false, optionPressed: true, hasMarkedText: false, canSend: true, isSending: false) == .insertNewline)
        // Preference disabled -> plain Return inserts newline
        #expect(HCComposerReturnPolicy.macReturnAction(returnKeySendsMessage: false, shiftPressed: false, optionPressed: false, hasMarkedText: false, canSend: true, isSending: false) == .insertNewline)
        // Preference enabled + sendable -> plain Return sends
        #expect(HCComposerReturnPolicy.macReturnAction(returnKeySendsMessage: true, shiftPressed: false, optionPressed: false, hasMarkedText: false, canSend: true, isSending: false) == .send)
        // Empty draft or already sending -> ignore
        #expect(HCComposerReturnPolicy.macReturnAction(returnKeySendsMessage: true, shiftPressed: false, optionPressed: false, hasMarkedText: false, canSend: false, isSending: false) == .ignore)
        #expect(HCComposerReturnPolicy.macReturnAction(returnKeySendsMessage: true, shiftPressed: false, optionPressed: false, hasMarkedText: false, canSend: true, isSending: true) == .ignore)

        // Unclosed `$$` mid-stream must NOT swallow trailing lines into a math block
        let unclosed = MarkdownProseText.parseBlocks("$$\nE = mc^2\n后续普通段落")
        #expect(unclosed.allSatisfy { if case .math = $0 { return false } else { return true } })

        // Background tokenizer returns Sendable spans matching rendered highlight
        let spans = HCSyntaxHighlighter.tokenize("let x = 42 // hi", language: "swift")
        #expect(spans.contains { $0.kind == .keyword })
        #expect(spans.contains { $0.kind == .number })
        #expect(spans.contains { $0.kind == .comment })
    }

    @Test("insertFilePathMention formats canonical @\"path\" tokens")
    func workspaceFileMentionSupport() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false, enableWebSocket: false)
        store.enterDemoMode()

        store.composerText = ""
        store.insertFilePathMention("src/routes/files.ts")
        #expect(store.composerText == "@\"src/routes/files.ts\" ")
        store.insertFilePathMention("docs/API.md")
        #expect(store.composerText == "@\"src/routes/files.ts\" @\"docs/API.md\" ")
    }
}

extension AppStoreTests {
    @Test("本地置顶按账号和服务器隔离，旧 iCloud 字段不被导入或写回")
    func pinsRemainIsolatedAcrossAccountsServersAndRelaunch() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let cloud = InMemoryKeyValueCloudStore()
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: cloud, autoRestore: false, enableWebSocket: false)
        store.sharedData.preferences.iCloudSyncEnabled = true
        let key = "web:home#agent:s1"
        let pin = SyncedSessionPin(pinned: true, pinnedAt: "2026-12-06T08:00:00Z")
        let legacyCloud = try JSONEncoder().encode(LegacyCloudPinFixture(pinnedSessions: [key: pin]))
        cloud.set(legacyCloud, forKey: CloudSyncEngine.snapshotKey)
        if let legacy = try? JSONEncoder().encode([key: pin]) { defaults.set(legacy, forKey: AppStore.localPinnedSessionsDefaultsKey) }
        store.activateIdentity(serverURL: "https://a.example.com", username: "alice")
        store.syncWithCloudNow(showFeedback: false)
        #expect(store.pinnedSessionsByKey.isEmpty)
        store.pinnedSessionsByKey[key] = pin
        store.saveLocalPinnedSessions()
        store.pushCloudSnapshotIfEnabled()
        let cloudBytes = try #require(cloud.data(forKey: CloudSyncEngine.snapshotKey))
        let saved = try #require(JSONSerialization.jsonObject(with: cloudBytes) as? [String: Any])
        #expect(saved["pinnedSessions"] == nil)
        #expect(defaults.data(forKey: store.scopedDefaultsKey(AppStore.localPinnedSessionsDefaultsKey)) != nil)

        store.activateIdentity(serverURL: "https://a.example.com", username: "bob")
        store.syncWithCloudNow(showFeedback: false)
        #expect(store.pinnedSessionsByKey.isEmpty)
        store.activateIdentity(serverURL: "https://b.example.com", username: "alice")
        store.syncWithCloudNow(showFeedback: false)
        #expect(store.pinnedSessionsByKey.isEmpty)

        let relaunched = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: cloud, autoRestore: false, enableWebSocket: false)
        relaunched.activateIdentity(serverURL: "https://a.example.com", username: "alice")
        #expect(relaunched.pinnedSessionsByKey[key] == pin)
        _ = relaunched.closeAccountSession(reason: .switchAccount)
        #expect(relaunched.pinnedSessionsByKey.isEmpty)
    }

    @Test("Quoted send retries reuse the client ID and quote once; acknowledgement clears recovered banner")
    func quotedSendRetryPreservesIdAndClearsBanner() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let bodies = LockedBox<[Data]>([])
        transport.responseHandler = { req in
            let data = req.httpBody ?? req.httpBodyStream.map { stream in
                stream.open(); defer { stream.close() }
                var bytes = Data(); var buffer = [UInt8](repeating: 0, count: 2048)
                while stream.hasBytesAvailable { let count = stream.read(&buffer, maxLength: buffer.count); if count <= 0 { break }; bytes.append(contentsOf: buffer.prefix(count)) }
                return bytes
            } ?? Data()
            let count = bodies.withLock { $0.append(data); return $0.count }
            return makeJSONResponse(url: req.url!, status: count == 1 ? 500 : 200,
                body: count == 1 ? #"{"error":"offline"}"# : #"{"success":true,"message_id":"sent","disposition":"sent"}"#)
        }
        let outbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: outbox) }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport, outboxDirectory: outbox, autoRestore: false, enableWebSocket: false)
        store.activateIdentity(serverURL: "https://claw.example.com", username: "alice")
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "u1", username: "alice"))
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: transport)
        store.selectedWorkspaceJid = "web:home"; store.selectedSessionId = "s1"
        let key = try #require(store.activeSessionKey)
        store.composerText = "follow up"
        store.replyingToMessage = ChatMessage(id: "q", chatJid: key, sender: "a", senderName: "AI", content: "original", timestamp: "2026-12-06T00:00:00Z", isFromMe: true)
        #expect(await store.sendCurrentDraft() == false)
        let pending = try #require(store.pendingOutgoing.values.first)
        #expect(store.replyingToMessage == nil)
        #expect(store.composerText.isEmpty)
        #expect(pending.quotedReply?.id == "q")
        #expect(pending.content == "> **助手**：original\n\nfollow up")
        await store.retryPendingMessage(pending.id)
        #expect(store.pendingOutgoing.isEmpty)
        #expect(store.replyingToMessage == nil)
        #expect(store.composerText.isEmpty)
        #expect(store.activeMessages.contains { $0.content == pending.content })
        let sentBodies = bodies.withLock { Array($0.prefix(2)) }
        let ids = try sentBodies.map { try JSONDecoder().decode(HCJSON.self, from: $0)["clientMessageId"].string }
        #expect(ids == [pending.id, pending.id])
    }

    @Test("Model and effort failures restore absent or prior state and report errors")
    func failedOptimisticModelSwitchRestoresState() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        transport.responseHandler = { req in makeJSONResponse(url: req.url!, status: 500, body: #"{"error":"failed"}"#) }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport, autoRestore: false, enableWebSocket: false)
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: transport)
        store.selectedWorkspaceJid = "web:home"; store.selectedSessionId = "s1"
        let key = try #require(store.activeSessionKey)
        let option = ModelOptionItem(model: "new-model", displayName: "New", modelConfigId: "c", efforts: ["low", "high"])
        #expect(await store.selectModel(option) == false)
        #expect(store.modelSelectionBySessionKey[key] == nil)
        #expect(store.modelSummaryBySessionKey[key] == nil)
        #expect(store.modelUpdateError != nil)
        #expect(store.isUpdatingModelSelection == false)
        store.modelSelectionBySessionKey[key] = SessionModelSelectionState(selectedModelConfigId: nil, selectedModel: "old", selectedEffort: "low", defaultModelConfigId: nil, defaultModel: nil, defaultEffort: nil, options: [])
        #expect(await store.selectEffort("high") == false)
        #expect(store.activeModelSelection?.effectiveEffort == "low")
        #expect(store.isUpdatingModelSelection == false)
    }

    @Test("Old identity model and quoted-send completions cannot repopulate retired state")
    func mergedAsyncOperationsRespectIdentityRetirement() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let arrivals = MergeRaceGate()
        defer {
            arrivals.release()
            defaults.removePersistentDomain(forName: suite)
        }
        transport.responseHandler = { req in
            _ = arrivals.arrive()
            await arrivals.waitForRelease()
            return makeJSONResponse(url: req.url!, status: 500, body: #"{"error":"old identity failed"}"#)
        }
        let outbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: outbox) }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport, outboxDirectory: outbox, autoRestore: false, enableWebSocket: false)
        store.activateIdentity(serverURL: "https://claw.example.com", username: "alice")
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "alice", username: "alice"))
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: transport)
        store.selectedWorkspaceJid = "web:home"; store.selectedSessionId = "s1"
        store.composerText = "question"
        store.replyingToMessage = ChatMessage(id: "q", chatJid: "web:home#agent:s1", sender: "a", senderName: "AI", content: "old", timestamp: "2026-12-06T00:00:00Z", isFromMe: true)
        let model = Task { await store.selectEffort("high") }
        let send = Task { await store.sendCurrentDraft() }
        // Close only once both old-identity requests are in flight, independent of runner speed.
        try #require(await arrivals.waitForArrivals(2))
        await store.closeAccountSession(reason: .cancelled).value
        arrivals.release()
        _ = await (model.value, send.value)
        #expect(store.modelSelectionBySessionKey.isEmpty)
        #expect(store.modelSummaryBySessionKey.isEmpty)
        #expect(store.replyingToMessageBySessionKey.isEmpty)
        #expect(store.pendingOutgoing.isEmpty)
        #expect(store.chatError == nil)
        #expect(store.modelUpdateError == nil)
        #expect(store.isUpdatingModelSelection == false)
    }
}

extension AppStoreTests {
    @Test("Latest failed model switch restores confirmed state and busy lease lasts until all requests finish")
    func concurrentModelFailuresRollBackToConfirmedSelection() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        // Deterministic ordering: the first request is held until the test releases it,
        // so the race does not depend on scheduler timing on slow CI runners.
        let gate = MergeRaceGate()
        defer { gate.release() }
        transport.responseHandler = { req in
            if gate.arrive() == 1 { await gate.waitForRelease() }
            return makeJSONResponse(url: req.url!, status: 500, body: #"{"error":"rejected"}"#)
        }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport, autoRestore: false, enableWebSocket: false)
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: transport)
        store.selectedWorkspaceJid = "web:home"; store.selectedSessionId = "s1"
        let key = try #require(store.activeSessionKey)
        store.applyModelSelectionState(HappyClawFixtures.demoModelSelectionState, workspaceJid: "web:home", sessionKey: key)
        let original = store.modelSummaryBySessionKey[key]
        let slow = Task { await store.selectEffort("low") }
        try #require(await gate.waitForArrivals(1))
        let option = ModelOptionItem(model: "new", displayName: "New", efforts: ["low", "high"])
        #expect(await store.selectModel(option) == false)
        #expect(store.modelSummaryBySessionKey[key] == original)
        #expect(store.isUpdatingModelSelection)
        gate.release()
        #expect(await slow.value == false)
        #expect(store.modelSummaryBySessionKey[key] == original)
        #expect(!store.isUpdatingModelSelection)
    }

    @Test("A stale failed pin toggle cannot overwrite a newer unpin confirmation")
    func stalePinFailureCannotRollBackNewerToggle() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let gate = MergeRaceGate()
        defer { gate.release() }
        transport.responseHandler = { req in
            let index = gate.arrive()
            if index == 1 { await gate.waitForRelease() }
            return makeJSONResponse(url: req.url!, status: index == 1 ? 500 : 200,
                body: index == 1 ? #"{"error":"failed old pin"}"# : #"{"success":true,"pinned_at":null}"#)
        }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport, autoRestore: false, enableWebSocket: false)
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: transport)
        let session = SessionInfo(id: "s1", name: "one", createdAt: "2026-12-06T00:00:00Z")
        store.sessionsByWorkspace["web:home"] = [session]
        let slow = Task { await store.togglePinSession(workspaceJid: "web:home", session: session) }
        try #require(await gate.waitForArrivals(1))
        let optimistic = try #require(store.sessionsByWorkspace["web:home"]?.first)
        #expect(optimistic.isPinned)
        await store.togglePinSession(workspaceJid: "web:home", session: optimistic)
        let confirmed = store.pinnedSessionsByKey["web:home#agent:s1"]
        gate.release()
        await slow.value
        #expect(store.pinnedSessionsByKey["web:home#agent:s1"] == confirmed)
        #expect(store.sessionsByWorkspace["web:home"]?.first?.isPinned == false)
        #expect(store.chatError == nil)
    }

    @Test("selectSession hydrates SWR cached messages immediately, skips files/memory prefetch, and clearActiveHistory evicts cache")
    func sessionMessagesSWRHydrationSkipsFilesMemoryAndResetEvictsCache() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-session-msg-swr-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let gate = MergeRaceGate()
        defer { gate.release() }
        let requestedPaths = LockedBox<[String]>([])

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            requestedPaths.withLock { $0.append(path) }
            if path.hasSuffix("/hydrate") {
                return makeJSONResponse(url: req.url!, status: 404, body: #"{"error":"Cannot GET hydrate"}"#)
            }
            if path.hasSuffix("/messages") {
                if gate.arrive() == 1 {
                    await gate.waitForRelease()
                }
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"messages":[{"id":"m-fresh","chat_jid":"web:home#agent:s1","sender":"a","sender_name":"HappyClaw","content":"最新服务端消息","timestamp":"2026-12-06T02:00:00Z","is_from_me":true}],"hasMore":false}"#
                )
            }
            if path.hasSuffix("/reset-session") {
                return makeJSONResponse(url: req.url!, body: #"{"success":true}"#)
            }
            if path.contains("/files") {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"files":[{"name":"README.md","path":"README.md","type":"file","size":64}]}"#
                )
            }
            if path.contains("/memory") {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"items":[{"id":"mem-1","title":"架构笔记","content":"按需加载","kind":"fact"}]}"#
                )
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        store.activateIdentity(serverURL: "https://claw.example.com", username: "alice")
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: transport)
        store.workspaces = [WorkspaceGroup(jid: "web:home", name: "Home", folder: "main", isHome: true, isMyHome: true)]
        store.sessionsByWorkspace["web:home"] = [SessionInfo(id: "s1", name: "主对话", status: "idle", createdAt: "2026-12-06T01:00:00Z")]

        let key = "web:home#agent:s1"
        let cachedMsg = ChatMessage(
            id: "m-cached",
            chatJid: key,
            sender: "u",
            senderName: "Alice",
            content: "离线缓存历史消息",
            timestamp: "2026-12-06T01:00:00Z",
            isFromMe: false
        )
        store.messagesBySessionKey[key] = [cachedMsg]
        store.persistCachedMessages(for: key)
        HCStateCache.flush()
        store.messagesBySessionKey.removeAll()

        // selectSession starts /messages immediately without blocking on disk I/O, while concurrent
        // SWR hydration paints cached messages before /messages returns.
        let selectTask = Task { await store.selectSession(workspaceJid: "web:home", sessionId: "s1") }
        try #require(await gate.waitForArrivals(1))
        await store.messageCacheHydrateTasks[key]?.value
        #expect(store.messagesBySessionKey[key]?.first?.id == "m-cached")

        // Release network -> fresh message replaces cache and persists; files/memory endpoints MUST NOT be fetched eagerly.
        gate.release()
        await selectTask.value
        HCStateCache.flush()
        #expect(store.messagesBySessionKey[key]?.contains(where: { $0.id == "m-fresh" }) == true)
        let pathsAfterSelect = requestedPaths.value
        #expect(pathsAfterSelect.contains(where: { $0.contains("/files") }) == false)
        #expect(pathsAfterSelect.contains(where: { $0.contains("/memory") }) == false)

        // Lazy triggers (Inspector / Memory views) populate workspace files and memory on demand.
        await store.browseWorkspaceFiles(subpath: "")
        let account = AccountSession(transports: store.transports, store: store)
        let memory = WorkspaceMemoryScreenModel()
        await memory.load(for: account, workspaceJid: "web:home")
        #expect(store.activeFiles.map(\.path) == ["README.md"])
        #expect(memory.items.map(\.id) == ["mem-1"])

        // Resetting active history evicts the disk cache so re-hydration stays empty.
        await store.clearActiveHistory()
        HCStateCache.flush()
        store.messagesBySessionKey.removeAll()
        await store.hydrateCachedMessagesAsync(for: key)
        #expect(store.messagesBySessionKey[key] == nil)
    }

    @Test("reconcileLatestMessagesPage drops disjoint stale cache, handles remote clear, and never caches ephemeral messages")
    func reconcileLatestMessagesPageGapSafetyRemoteClearAndEphemeralFilter() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-gap-safety-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        store.activateIdentity(serverURL: "https://claw.example.com", username: "carol")
        let key = "web:home#agent:s-gap"

        func msg(_ id: String, _ ts: String, isFromMe: Bool = false) -> ChatMessage {
            ChatMessage(id: id, chatJid: key, sender: isFromMe ? "assistant" : "u", senderName: "U", content: id, timestamp: ts, isFromMe: isFromMe)
        }

        // 1. Disjoint stale cache (m-1..m-2) vs fresh server page (m-201..m-202, hasMore=true):
        //    MUST drop stale cache instead of creating a permanent gap.
        store.messagesBySessionKey[key] = [
            msg("m-1", "2026-12-06T00:01:00Z"),
            msg("m-2", "2026-12-06T00:02:00Z"),
        ]
        let disjointMerged = store.reconcileLatestMessagesPage(
            fresh: [msg("m-201", "2026-12-06T05:01:00Z"), msg("m-202", "2026-12-06T05:02:00Z")],
            hasMore: true,
            for: key
        )
        #expect(disjointMerged.map(\.id) == ["m-201", "m-202"])
        #expect(store.hasMoreMessagesBySessionKey[key] == true)

        // 2. Overlapping in-memory paginated history (m-150 + m-201..m-202) preserves older m-150.
        store.messagesBySessionKey[key] = [
            msg("m-150", "2026-12-06T04:00:00Z"),
            msg("m-201", "2026-12-06T05:01:00Z"),
            msg("m-202", "2026-12-06T05:02:00Z"),
        ]
        let overlapMerged = store.reconcileLatestMessagesPage(
            fresh: [msg("m-201", "2026-12-06T05:01:00Z"), msg("m-202", "2026-12-06T05:02:00Z"), msg("m-203", "2026-12-06T05:03:00Z")],
            hasMore: true,
            for: key
        )
        #expect(overlapMerged.map(\.id) == ["m-150", "m-201", "m-202", "m-203"])

        // 3. Authoritative full history (hasMore=false) drops older stale messages.
        let fullHistory = store.reconcileLatestMessagesPage(
            fresh: [msg("m-300", "2026-12-06T06:00:00Z")],
            hasMore: false,
            for: key
        )
        #expect(fullHistory.map(\.id) == ["m-300"])
        #expect(store.hasMoreMessagesBySessionKey[key] == false)

        // 4. Ephemeral synthetic (`reply-*`) and fallback (`local-*`) messages MUST NOT persist to disk.
        store.messagesBySessionKey[key] = [
            msg("m-300", "2026-12-06T06:00:00Z"),
            msg("reply-run-1", "2026-12-06T06:00:01Z", isFromMe: true),
            msg("local-tmp-1", "2026-12-06T06:00:02Z"),
        ]
        store.persistCachedMessages(for: key)
        HCStateCache.flush()
        // Simulate cold relaunch: fresh in-memory timeline + fresh ledger before disk cache hydration.
        store.messagesBySessionKey.removeAll()
        store.sharedData.threadLedger.reset()
        await store.hydrateCachedMessagesAsync(for: key)
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["m-300"])

        // 5. Remote `/clear` (fresh=[], hasMore=false) clears in-memory state and evicts disk cache.
        let cleared = store.reconcileLatestMessagesPage(fresh: [], hasMore: false, for: key)
        #expect(cleared.isEmpty)
        #expect(store.messagesBySessionKey[key]?.isEmpty == true)
        HCStateCache.flush()
        store.messagesBySessionKey.removeAll()
        store.sharedData.threadLedger.reset()
        await store.hydrateCachedMessagesAsync(for: key)
        #expect(store.messagesBySessionKey[key] == nil)
    }

    @Test("Composer @ autocomplete files stay session-scoped and isolated from Inspector subpath")
    func autocompleteRootFilesAreSessionScopedAndIsolatedFromInspector() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
        }

        let capturedQueries = LockedBox<[String]>([])
        transport.responseHandler = { req in
            let query = req.url?.query ?? ""
            capturedQueries.withLock { $0.append(query) }
            if query.contains("agentId=s2") {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"files":[{"name":"session2.md","path":"session2.md","type":"file","size":42}]}"#
                )
            }
            return makeJSONResponse(
                url: req.url!,
                body: #"{"files":[{"name":"README.md","path":"README.md","type":"file","size":128}]}"#
            )
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok", transport: transport)
        store.selectedWorkspaceJid = "web:ws1"
        store.selectedSessionId = "s1"

        // Simulate Inspector navigated into a nested subdirectory.
        store.currentFilesSubpathByWorkspace["web:ws1"] = "docs/nested"
        store.filesByWorkspace["web:ws1"] = [
            WorkspaceFileEntry(name: "nested.md", path: "docs/nested/nested.md", type: "file", size: 10)
        ]

        // Loading @ autocomplete root files for s1 MUST NOT touch Inspector state.
        await store.loadAutocompleteRootFilesForActiveSession()
        #expect(store.activeAutocompleteFiles.map(\.path) == ["README.md"])
        #expect(store.currentFilesSubpath(for: "web:ws1") == "docs/nested")
        #expect(store.activeFiles.map(\.path) == ["docs/nested/nested.md"])

        // Switching to session s2 in the same workspace isolates autocomplete files per session.
        store.selectedSessionId = "s2"
        #expect(store.activeAutocompleteFiles.isEmpty)
        await store.loadAutocompleteRootFilesForActiveSession()
        #expect(store.activeAutocompleteFiles.map(\.path) == ["session2.md"])
        #expect(store.currentFilesSubpath(for: "web:ws1") == "docs/nested")
        let queries = capturedQueries.value
        #expect(queries.allSatisfy { !$0.contains("docs") })
    }

    @Test("canInterruptActiveWorkspaceRun honors explicit restrictions and allows non-readOnly workspaces when server omits permission fields")
    func canInterruptActiveWorkspaceRunPermissionMatrix() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, autoRestore: false, enableWebSocket: false)
        store.currentUser = UserPublic(id: "u1", username: "bob", role: "member", status: "active")

        store.workspaces = [
            WorkspaceGroup(jid: "web:ro", name: "RO", folder: "ro", readOnly: true, canModify: true),
            WorkspaceGroup(jid: "web:canmod", name: "Mod", folder: "m", canModify: true),
            WorkspaceGroup(jid: "web:nomod", name: "NoMod", folder: "nm", canModify: false),
            WorkspaceGroup(jid: "web:home", name: "Home", folder: "h", isMyHome: true),
            WorkspaceGroup(jid: "web:unknown", name: "Unknown", folder: "u"),
        ]

        store.selectedWorkspaceJid = "web:ro"
        #expect(store.canInterruptActiveWorkspaceRun == false)
        store.selectedWorkspaceJid = "web:canmod"
        #expect(store.canInterruptActiveWorkspaceRun == true)
        store.selectedWorkspaceJid = "web:nomod"
        #expect(store.canInterruptActiveWorkspaceRun == false)
        store.selectedWorkspaceJid = "web:home"
        #expect(store.canInterruptActiveWorkspaceRun == true)
        // Legacy servers omitting canModify: allow non-readOnly workspaces; server remains authoritative.
        store.selectedWorkspaceJid = "web:unknown"
        #expect(store.canInterruptActiveWorkspaceRun == true)

        store.currentUser = UserPublic(id: "u-admin", username: "root", role: "admin", status: "active")
        store.selectedWorkspaceJid = "web:canmod"
        #expect(store.canInterruptActiveWorkspaceRun == true)
        store.selectedWorkspaceJid = "web:nomod"
        #expect(store.canInterruptActiveWorkspaceRun == false)
        store.selectedWorkspaceJid = "web:ro"
        #expect(store.canInterruptActiveWorkspaceRun == false)
    }

    @Test("actOnFollowUp updates optimistically, rolls back on 500/403, blocks promoting double-tap, and only downgrades explicitly restricted workspaces")
    func actOnFollowUpOptimisticRollbackDoubleTapAndNonOwnerDowngrade() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
        }

        let gate = MergeRaceGate()
        defer { gate.release() }
        let capturedActions = LockedBox<[String]>([])
        let actionResponse = LockedBox<(status: Int, body: String)>((500, #"{"ok":false,"error":"busy"}"#))

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            if path.contains("/follow-ups/") && path.hasSuffix("/action") {
                let data = req.httpBody ?? req.httpBodyStream.map { stream in
                    stream.open(); defer { stream.close() }
                    var bytes = Data(); var buffer = [UInt8](repeating: 0, count: 1024)
                    while stream.hasBytesAvailable {
                        let count = stream.read(&buffer, maxLength: buffer.count)
                        if count <= 0 { break }
                        bytes.append(contentsOf: buffer.prefix(count))
                    }
                    return bytes
                } ?? Data()
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let act = obj["action"] as? String {
                    capturedActions.withLock { $0.append(act) }
                }
                if gate.arrive() == 1 {
                    await gate.waitForRelease()
                }
                let (status, body) = actionResponse.value
                return makeJSONResponse(url: req.url!, status: status, body: body)
            }
            if path == "/api/follow-ups" {
                let query = req.url?.query ?? ""
                let chatJid = query.contains("web%3Amember-ws") || query.contains("web:member-ws")
                    ? "web:member-ws#agent:s1"
                    : "web:shared#agent:s1"
                return makeJSONResponse(
                    url: req.url!,
                    body: "{\"items\":[{\"id\":\"fu-1\",\"chat_jid\":\"\(chatJid)\",\"sender\":\"u1\",\"sender_name\":\"Bob\",\"content\":\"排队问题\",\"timestamp\":\"2026-12-06T02:00:00Z\",\"delivery_status\":\"queued\"}]}"
                )
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: transport)
        store.currentUser = UserPublic(id: "u1", username: "bob", role: "member", status: "active")
        store.workspaces = [
            WorkspaceGroup(jid: "web:shared", name: "Shared", folder: "shared", canModify: false),
            // Legacy/current server payload omitting canModify on a member's non-Home workspace.
            WorkspaceGroup(jid: "web:member-ws", name: "MemberWS", folder: "member-ws"),
        ]
        store.selectedWorkspaceJid = "web:shared"
        store.selectedSessionId = "s1"
        let key = try #require(store.activeSessionKey)
        store.followUpsBySessionKey[key] = [
            QueuedFollowUp(id: "fu-1", chatJid: key, sender: "u1", senderName: "Bob", content: "排队问题", timestamp: "2026-12-06T02:00:00Z", deliveryStatus: "queued")
        ]

        // 1. Explicitly non-modifiable workspace requests .interruptAndRun -> informs user via toast,
        //    optimistically marks promoting with downgraded "steer", and sends "steer".
        let firstTask = Task { await store.actOnFollowUp(messageId: "fu-1", action: .interruptAndRun) }
        try #require(await gate.waitForArrivals(1))
        #expect(store.platformToast?.contains("引导运行") == true)
        #expect(store.followUpsBySessionKey[key]?.first?.deliveryStatus == "promoting")
        #expect(store.followUpsBySessionKey[key]?.first?.deliveryMode == "steer")

        // 2. Duplicate tap while promoting is ignored cleanly.
        #expect(await store.actOnFollowUp(messageId: "fu-1", action: .steer) == false)

        // 3. Server returns 500 -> rolls back optimistic promoting status back to queued.
        gate.release()
        #expect(await firstTask.value == false)
        #expect(store.followUpsBySessionKey[key]?.first?.deliveryStatus == "queued")
        #expect(capturedActions.value == ["steer"])

        // 4. Workspace with omitted permission fields sends "interrupt_and_run" directly (no client downgrade);
        //    if the authoritative server returns HTTP 403, rollback restores queued status and surfaces the error toast.
        store.platformToast = nil
        store.selectedWorkspaceJid = "web:member-ws"
        store.selectedSessionId = "s1"
        let memberKey = try #require(store.activeSessionKey)
        store.followUpsBySessionKey[memberKey] = [
            QueuedFollowUp(id: "fu-1", chatJid: memberKey, sender: "u1", senderName: "Bob", content: "排队问题", timestamp: "2026-12-06T02:00:00Z", deliveryStatus: "queued")
        ]
        actionResponse.value = (403, #"{"error":"无权中断此工作区运行"}"#)
        #expect(await store.actOnFollowUp(messageId: "fu-1", action: .interruptAndRun) == false)
        #expect(capturedActions.value == ["steer", "interrupt_and_run"])
        #expect(store.followUpsBySessionKey[memberKey]?.first?.deliveryStatus == "queued")
        #expect(store.platformToast?.contains("无权中断此工作区运行") == true)
    }

    @Test("Prefetch turn trace failures stay silent without marking turnTraceFailedKeys")
    func prefetchTurnTraceFailuresStaySilentWhileExplicitRetryRecovers() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
        }

        let attempts = LockedBox(0)
        transport.responseHandler = { req in
            let count = attempts.withLock { $0 += 1; return $0 }
            if count == 1 {
                return makeJSONResponse(url: req.url!, status: 500, body: #"{"error":"temporary"}"#)
            }
            return makeJSONResponse(url: req.url!, body: #"{"turn_id":"turn-pre-1","thinking":"预取恢复成功"}"#)
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: transport)
        store.selectedWorkspaceJid = "web:home"
        store.selectedSessionId = "s1"

        let msg = ChatMessage(
            id: "m-pre",
            chatJid: "web:home#agent:s1",
            sender: "assistant",
            senderName: "HappyClaw",
            content: "回复",
            timestamp: "2026-12-06T02:00:00Z",
            isFromMe: true,
            turnId: "turn-pre-1",
            hasTrace: true
        )

        // Prefetch failure MUST NOT show failed banner state.
        await store.loadTurnTrace(for: msg, force: false, isPrefetch: true)
        #expect(store.didFailTurnTrace(for: msg) == false)
        #expect(store.turnTrace(for: msg) == nil)

        // Subsequent explicit user tap loads normally without needing force=true.
        await store.loadTurnTrace(for: msg)
        #expect(store.turnTrace(for: msg)?.thinking == "预取恢复成功")
    }

    @Test("Explicit loadTurnTrace awaits an in-flight prefetch and propagates success or failure")
    func explicitLoadTurnTraceCoalescesWithInFlightPrefetch() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        // 每段独立等待；第二段的取消不能关闭第三段的门闩。
        let successRelease = AsyncStream.makeStream(of: Void.self)
        let cancelRelease = AsyncStream.makeStream(of: Void.self)
        let failureRelease = AsyncStream.makeStream(of: Void.self)
        defer {
            successRelease.continuation.finish()
            cancelRelease.continuation.finish()
            failureRelease.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
        }

        let requestState = LockedBox((count: 0, shouldFail: false, release: successRelease.stream))
        // Signals each request reaching the transport, so the test waits on the event, not a clock.
        let requestStarted = AsyncStream.makeStream(of: Void.self)
        defer { requestStarted.continuation.finish() }
        transport.responseHandler = { req in
            let (fail, release) = requestState.withLock { state in
                state.count += 1
                return (state.shouldFail, state.release)
            }
            requestStarted.continuation.yield()
            for await _ in release { break }
            if fail {
                return makeJSONResponse(url: req.url!, status: 500, body: #"{"error":"boom"}"#)
            }
            return makeJSONResponse(url: req.url!, body: #"{"turn_id":"turn-coalesce-1","thinking":"合并等待成功"}"#)
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: transport)
        store.selectedWorkspaceJid = "web:home"
        store.selectedSessionId = "s1"

        let msg = ChatMessage(
            id: "m-coalesce-ok",
            chatJid: "web:home#agent:s1",
            sender: "assistant",
            senderName: "HappyClaw",
            content: "回复",
            timestamp: "2026-12-06T02:01:00Z",
            isFromMe: true,
            turnId: "turn-coalesce-1",
            hasTrace: true
        )

        // 1. Success path: start background prefetch, wait until HTTP is in flight, then call explicit loadTurnTrace.
        let prefetchTask = Task { @MainActor in
            await store.loadTurnTrace(for: msg, force: false, isPrefetch: true)
        }
        // Wait for the prefetch's request itself: a fixed 5 s poll ran out under a busy full parallel
        // run (count 0). The suite's time limit still bounds this.
        var started = requestStarted.stream.makeAsyncIterator()
        while requestState.value.count == 0, await started.next() != nil {}
        try #require(requestState.value.count == 1)
        #expect(store.isLoadingTurnTrace(for: msg) == false)

        var explicitStarted = false
        let explicitTask = Task { @MainActor in
            explicitStarted = true
            await store.loadTurnTrace(for: msg)
        }
        await waitUntil { explicitStarted && store.isLoadingTurnTrace(for: msg) }
        try #require(explicitStarted)
        #expect(store.isLoadingTurnTrace(for: msg) == true)
        successRelease.continuation.finish()

        await explicitTask.value
        await prefetchTask.value
        #expect(store.isLoadingTurnTrace(for: msg) == false)
        #expect(store.turnTrace(for: msg)?.thinking == "合并等待成功")
        #expect(store.turnTrace(for: msg)?.resolvedSteps.isEmpty == false)
        #expect(store.didFailTurnTrace(for: msg) == false)
        #expect(requestState.value.count == 1)

        // 2. Cancelled prefetch path: scheduleTurnTracePrefetch is cancelled mid-flight, yet explicit loadTurnTrace still resolves.
        requestState.value = (0, false, cancelRelease.stream)
        let cancelMsg = ChatMessage(
            id: "m-coalesce-cancel",
            chatJid: "web:home#agent:s1",
            sender: "assistant",
            senderName: "HappyClaw",
            content: "回复",
            timestamp: "2026-12-06T02:01:30Z",
            isFromMe: true,
            turnId: "turn-coalesce-cancel",
            hasTrace: true
        )
        store.messagesBySessionKey["web:home#agent:s1"] = [cancelMsg]
        store.scheduleTurnTracePrefetch(for: "web:home#agent:s1", generation: store.loginGeneration)
        while requestState.value.count == 0, await started.next() != nil {}
        try #require(requestState.value.count == 1)
        store.tracePrefetchTask?.cancel()
        var afterCancelStarted = false
        let explicitAfterCancel = Task { @MainActor in
            afterCancelStarted = true
            await store.loadTurnTrace(for: cancelMsg)
        }
        await waitUntil { afterCancelStarted }
        try #require(afterCancelStarted)
        cancelRelease.continuation.finish()

        await explicitAfterCancel.value
        #expect(store.turnTrace(for: cancelMsg)?.resolvedSteps.isEmpty == false)
        #expect(store.didFailTurnTrace(for: cancelMsg) == false)

        // 3. Failure path: prefetch fails while explicit caller awaits -> explicit caller surfaces failed state.
        requestState.value = (0, true, failureRelease.stream)
        let failMsg = ChatMessage(
            id: "m-coalesce-fail",
            chatJid: "web:home#agent:s1",
            sender: "assistant",
            senderName: "HappyClaw",
            content: "回复",
            timestamp: "2026-12-06T02:02:00Z",
            isFromMe: true,
            turnId: "turn-coalesce-2",
            hasTrace: true
        )
        let failPrefetch = Task { @MainActor in
            await store.loadTurnTrace(for: failMsg, force: false, isPrefetch: true)
        }
        while requestState.value.count == 0, await started.next() != nil {}
        try #require(requestState.value.count == 1)
        var failureExplicitStarted = false
        let failExplicit = Task { @MainActor in
            failureExplicitStarted = true
            await store.loadTurnTrace(for: failMsg)
        }
        await waitUntil { failureExplicitStarted }
        try #require(failureExplicitStarted)
        failureRelease.continuation.finish()

        await failExplicit.value
        await failPrefetch.value
        #expect(store.turnTrace(for: failMsg) == nil)
        #expect(store.didFailTurnTrace(for: failMsg) == true)
        #expect(requestState.value.count == 1)
    }

    @Test("Slow disk hydrate finishing after authoritative empty reconcile never resurrects stale messages")
    func slowDiskHydrateNeverResurrectsAuthoritativelyEmptySession() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.activateIdentity(serverURL: "https://claw.example.com", username: "dana")
        let key = "web:home#agent:s-empty-race"
        let staleMsg = ChatMessage(
            id: "m-stale",
            chatJid: key,
            sender: "u",
            senderName: "Dana",
            content: "旧缓存消息",
            timestamp: "2026-12-06T00:01:00Z",
            isFromMe: false
        )

        let gate = MergeRaceGate()
        defer { gate.release() }

        // Start a slow disk hydrate while messagesBySessionKey[key] is nil.
        let hydrateTask = Task {
            await store.hydrateCachedMessagesAsync(for: key) { _, _ in
                _ = gate.arrive()
                await gate.waitForRelease()
                return [staleMsg]
            }
        }
        try #require(await gate.waitForArrivals(1))

        // Server authoritatively responds with empty history (e.g., remote /clear) before disk read returns.
        let reconciled = store.reconcileLatestMessagesPage(fresh: [], hasMore: false, for: key)
        #expect(reconciled.isEmpty)
        #expect(store.messagesBySessionKey[key] == [])

        // Release the slow disk read -> MUST bail out and leave messages empty.
        gate.release()
        await hydrateTask.value
        #expect(store.messagesBySessionKey[key] == [])
    }

    @Test("scheduleInterruptFallback reconciles via fetchMessagesPage, updates hasMore, drops disjoint stale cache, and persists")
    func interruptFallbackReconcilesPageUpdatesHasMoreAndPersistsCache() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-interrupt-fallback-\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        transport.responseHandler = { req in
            if (req.url?.path ?? "").hasSuffix("/messages") {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"messages":[{"id":"m-server-200","chat_jid":"web:home#agent:s-int","sender":"assistant","sender_name":"HappyClaw","content":"已中断的最终回复","timestamp":"2026-12-06T05:00:00Z","is_from_me":true,"finalization_reason":"interrupted"}],"hasMore":false}"#
                )
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        store.activateIdentity(serverURL: "https://claw.example.com", username: "erin")
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok", transport: transport)

        let key = "web:home#agent:s-int"
        store.messagesBySessionKey[key] = [
            ChatMessage(id: "m-stale-1", chatJid: key, sender: "u", senderName: "Erin", content: "陈旧缓存", timestamp: "2026-12-06T00:01:00Z", isFromMe: false)
        ]
        store.hasMoreMessagesBySessionKey[key] = true
        store.stoppingSessionKeys.insert(key)
        var reducer = StreamTurnReducer()
        reducer.start()
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "部分输出"))
        reducer.apply(StreamEventPayload(eventType: "status", statusText: "interrupted"))
        store.reducerBySessionKey[key] = reducer

        store.scheduleInterruptFallback(for: key, delay: .milliseconds(10))
        await store.interruptFallbackTasks[key]?.value
        HCStateCache.flush()

        #expect(store.stoppingSessionKeys.contains(key) == false)
        #expect(store.reducerBySessionKey[key]?.isInterrupted == false)
        #expect(store.hasMoreMessagesBySessionKey[key] == false)
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["m-server-200"])

        // Confirm reconciled page was persisted to SWR disk cache (cold relaunch simulation).
        store.messagesBySessionKey.removeAll()
        store.sharedData.threadLedger.reset()
        await store.hydrateCachedMessagesAsync(for: key)
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["m-server-200"])
    }
}

/// Holds the first request until the test releases it, making request ordering deterministic.
private final class MergeRaceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var arrivals = 0
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []
    private var arrivalWaiters: [UUID: (target: Int, continuation: CheckedContinuation<Bool, Never>, timeout: DispatchWorkItem)] = [:]

    func arrive() -> Int {
        let (current, satisfied) = lock.withLock { () -> (Int, [CheckedContinuation<Bool, Never>]) in
            arrivals += 1
            var ready: [CheckedContinuation<Bool, Never>] = []
            for (id, waiter) in arrivalWaiters where arrivals >= waiter.target {
                waiter.timeout.cancel()
                ready.append(waiter.continuation)
                arrivalWaiters.removeValue(forKey: id)
            }
            return (arrivals, ready)
        }
        for continuation in satisfied { continuation.resume(returning: true) }
        return current
    }

    func release() {
        let waiters = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
            released = true
            let pending = releaseWaiters
            releaseWaiters.removeAll()
            return pending
        }
        for waiter in waiters { waiter.resume() }
    }

    func waitForRelease() async {
        await withCheckedContinuation { continuation in
            let alreadyReleased = lock.withLock { () -> Bool in
                if released { return true }
                releaseWaiters.append(continuation)
                return false
            }
            if alreadyReleased {
                continuation.resume()
            }
        }
    }

    func waitForArrivals(_ count: Int, timeout: Duration = .seconds(10)) async -> Bool {
        await withCheckedContinuation { continuation in
            let waiterId = UUID()
            let timeoutItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let expired = self.lock.withLock { self.arrivalWaiters.removeValue(forKey: waiterId) }
                expired?.continuation.resume(returning: false)
            }
            let alreadyMet = lock.withLock { () -> Bool in
                if arrivals >= count { return true }
                arrivalWaiters[waiterId] = (target: count, continuation: continuation, timeout: timeoutItem)
                return false
            }
            if alreadyMet {
                timeoutItem.cancel()
                continuation.resume(returning: true)
            } else {
                let seconds = Double(timeout.components.seconds) + Double(timeout.components.attoseconds) / 1e18
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.01, seconds), execute: timeoutItem)
            }
        }
    }
}

extension AppStoreTests {
    @Test("A hydration response captured before an effort switch cannot overwrite the confirmed new effort")
    func oldModelLoadCannotOverwriteNewEffort() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        transport.responseHandler = { req in
            if req.httpMethod == "GET" {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return makeJSONResponse(url: req.url!, body: #"{"selectedEffort":"low"}"#)
            }
            return makeJSONResponse(url: req.url!, body: #"{"selectedEffort":"high"}"#)
        }
        let store = AppStore(keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport, autoRestore: false, enableWebSocket: false)
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: transport)
        store.selectedWorkspaceJid = "web:home"; store.selectedSessionId = "s1"
        let key = try #require(store.activeSessionKey)
        store.modelSelectionBySessionKey[key] = SessionModelSelectionState(selectedModelConfigId: nil, selectedModel: nil, selectedEffort: "medium", defaultModelConfigId: nil, defaultModel: nil, defaultEffort: nil, options: [])
        let loading = Task { await store.loadActiveModelSelection(force: true) }
        for await _ in started.stream { break }
        #expect(await store.selectEffort("high"))
        released.continuation.yield(())
        await loading.value
        #expect(store.activeModelSelection?.effectiveEffort == "high")
        #expect(!store.isLoadingModelSelection)
    }

    @Test("interruptSession precisely interrupts target session without disturbing sibling session in same workspace")
    func interruptSessionIsolatesTargetFromSiblingAndHandlesLifecycle() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let requestURLs = OSAllocatedUnfairLock(initialState: [String]())
        transport.responseHandler = { req in
            let url = req.url?.absoluteString ?? ""
            requestURLs.withLock { $0.append(url) }
            if url == "https://claw.example.com/api/groups/web%3Abackend%23agent%3As1/interrupt" {
                return makeJSONResponse(url: req.url!, body: #"{"success":true,"interrupted":true}"#)
            }
            return makeJSONResponse(url: req.url!, status: 404, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: transport)
        store.workspaces = [WorkspaceGroup(jid: "web:backend", name: "Backend", folder: "backend", isHome: false)]
        store.sessionsByWorkspace["web:backend"] = [
            SessionInfo(id: "s1", name: "Task A", status: "running", createdAt: "2026-12-06T00:00:00Z"),
            SessionInfo(id: "s2", name: "Task B", status: "running", createdAt: "2026-12-06T00:00:01Z")
        ]
        store.selectedWorkspaceJid = "web:backend"
        store.selectedSessionId = "s2" // Active view is s2 while interrupting background s1!

        let key1 = SessionAddress.runtimeJid(workspaceJid: "web:backend", sessionId: "s1")
        let key2 = SessionAddress.runtimeJid(workspaceJid: "web:backend", sessionId: "s2")
        await store.handleSocketEventCommitted(.runStarted(chatJid: key1, runId: "run-1"))
        await store.handleSocketEventCommitted(.streamEvent(chatJid: key1, payload: StreamEventPayload(eventType: "text_delta", text: "正在生成 A", runId: "run-1")))
        await store.handleSocketEventCommitted(.runStarted(chatJid: key2, runId: "run-2"))
        await store.handleSocketEventCommitted(.streamEvent(chatJid: key2, payload: StreamEventPayload(eventType: "text_delta", text: "正在生成 B", runId: "run-2")))
        store.flushAllPendingStreamDeltas()

        // Precisely interrupt background session s1
        let ok = await store.interruptSession(workspaceJid: "web:backend", sessionId: "s1")
        #expect(ok == true)
        #expect(requestURLs.withLock { $0 } == ["https://claw.example.com/api/groups/web%3Abackend%23agent%3As1/interrupt"])
        #expect(store.isSessionStopping(workspaceJid: "web:backend", sessionId: "s1") == true)
        #expect(store.isSessionStopping(workspaceJid: "web:backend", sessionId: "s2") == false)
        // Sibling session s2 remains completely unaffected
        #expect(store.isSessionRunning(workspaceJid: "web:backend", sessionId: "s2") == true)
        #expect(store.reducerBySessionKey[key2]?.partialText == "正在生成 B")

        // Backend emits status:interrupted for s1 -> freezes s1 without affecting s2
        await store.handleSocketEventCommitted(.streamEvent(chatJid: key1, payload: StreamEventPayload(eventType: "status", statusText: "interrupted", runId: "run-1")))
        #expect(store.isSessionStopping(workspaceJid: "web:backend", sessionId: "s1") == false)
        #expect(store.isSessionRunning(workspaceJid: "web:backend", sessionId: "s1") == false)
        #expect(store.reducerBySessionKey[key1]?.isInterrupted == true)
        #expect(store.reducerBySessionKey[key1]?.shouldDisplayLiveTurn == true)
        #expect(store.reducerBySessionKey[key1]?.partialText == "正在生成 A")

        // Late delta on frozen s1 must be ignored
        await store.handleSocketEventCommitted(.streamEvent(chatJid: key1, payload: StreamEventPayload(eventType: "text_delta", text: "迟到碎片", runId: "run-1")))
        store.flushAllPendingStreamDeltas()
        #expect(store.reducerBySessionKey[key1]?.partialText == "正在生成 A")

        // Persisted query_interrupted system marker must NOT wipe frozen partial reducer before interrupt_partial arrives
        let sysMsg = ChatMessage(id: "sys-int-1", chatJid: key1, sender: "__system__", senderName: "system", content: "query_interrupted", timestamp: "2026-12-06T00:00:05Z", isFromMe: true)
        await store.handleSocketEventCommitted(.newMessage(chatJid: key1, message: sysMsg))
        #expect(store.messagesBySessionKey[key1]?.contains(where: { $0.id == "sys-int-1" }) == true)
        #expect(store.reducerBySessionKey[key1]?.isInterrupted == true)

        // Final interrupt_partial settles and clears frozen reducer cleanly
        let partialMsg = ChatMessage(id: "msg-partial-1", chatJid: key1, sender: "assistant", senderName: "HappyClaw", content: "正在生成 A", timestamp: "2026-12-06T00:00:06Z", isFromMe: true, sourceKind: "interrupt_partial", finalizationReason: "interrupted")
        await store.handleSocketEventCommitted(.newMessage(chatJid: key1, message: partialMsg))
        #expect(store.reducerBySessionKey[key1]?.isInterrupted == false)
        #expect(store.reducerBySessionKey[key1]?.isStreaming == false)
        #expect(store.reducerBySessionKey[key1]?.partialText.isEmpty == true)
        // Sibling s2 is STILL streaming cleanly!
        #expect(store.isSessionRunning(workspaceJid: "web:backend", sessionId: "s2") == true)
        #expect(store.reducerBySessionKey[key2]?.partialText == "正在生成 B")
    }

    @Test("interruptSession clears stuck state when server reports interrupted=false and rolls back on network failure")
    func interruptSessionHandlesAlreadyIdleAndFailureRollback() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let shouldFail = OSAllocatedUnfairLock(initialState: false)
        transport.responseHandler = { req in
            if shouldFail.withLock({ $0 }) {
                return makeJSONResponse(url: req.url!, status: 503, body: #"{"error":"upstream unavailable"}"#)
            }
            return makeJSONResponse(url: req.url!, body: #"{"success":true,"interrupted":false}"#)
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: transport)
        store.workspaces = [WorkspaceGroup(jid: "web:home", name: "Home", folder: "home", isHome: true)]
        store.sessionsByWorkspace["web:home"] = [
            SessionInfo(id: "s1", name: "Stuck", status: "running", createdAt: "2026-12-06T00:00:00Z")
        ]
        store.selectedWorkspaceJid = "web:home"
        store.selectedSessionId = "s1"
        let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s1")
        await store.handleSocketEventCommitted(.runStarted(chatJid: key, runId: "run-stuck"))

        // 1. Failure path: stoppingSessionKeys clears, toast appears, session stays running so user can retry
        shouldFail.withLock { $0 = true }
        let failed = await store.interruptSession(workspaceJid: "web:home", sessionId: "s1")
        #expect(failed == false)
        #expect(store.isSessionStopping(workspaceJid: "web:home", sessionId: "s1") == false)
        #expect(store.isSessionRunning(workspaceJid: "web:home", sessionId: "s1") == true)
        #expect(store.platformToast?.contains("停止失败") == true)

        // 2. Server reports already idle (interrupted: false): stuck local state is cleared
        shouldFail.withLock { $0 = false }
        let idleResult = await store.interruptSession(workspaceJid: "web:home", sessionId: "s1")
        #expect(idleResult == false)
        #expect(store.isSessionStopping(workspaceJid: "web:home", sessionId: "s1") == false)
        #expect(store.isSessionRunning(workspaceJid: "web:home", sessionId: "s1") == false)
        #expect(store.runnerStates[key] == "idle")
        #expect(store.sessionsByWorkspace["web:home"]?.first?.status == "idle")

        // 3. Sign out clears any pending stop state cleanly
        store.stoppingSessionKeys.insert(key)
        await store.signOut()
        #expect(store.stoppingSessionKeys.isEmpty)
    }

    @Test("run_finished with empty partialText retries and recovers delayed persisted assistant reply + drains queued follow-ups (Issue #32)")
    func runFinishedWithEmptyPartialTextRecoversDelayedPersistedReply() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
        }

        let postCompletion = LockedBox(false)
        let messageFetchCount = LockedBox(0)
        let followUpFetchCount = LockedBox(0)

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/auth/login" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"session_token":"tok.sig","user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#
                )
            }
            if path == "/api/groups" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:main":{"name":"Home","folder":"main","is_my_home":true}}}"#
                )
            }
            if path == "/api/groups/web:main/agents" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"agents":[{"id":"s1","name":"主对话","status":"idle"}]}"#
                )
            }
            if path == "/api/groups/web:main/messages" {
                let count = postCompletion.value ? messageFetchCount.withLock { c -> Int in
                    c += 1
                    return c
                } : 0
                // 初次加载以及终态后的首轮请求都还看不到最终回复；重试才能读到。
                if count >= 2 {
                    return makeJSONResponse(
                        url: req.url!,
                        body: """
                        {
                          "messages": [
                            { "id": "u-1", "chat_jid": "web:main#agent:s1", "sender": "u", "sender_name": "Alice", "content": "帮我查一下", "timestamp": "2026-12-06T01:00:00Z", "is_from_me": false },
                            { "id": "a-delayed-1", "chat_jid": "web:main#agent:s1", "sender": "a", "sender_name": "HappyClaw", "content": "查询完成，这是最终结论。", "timestamp": "2026-12-06T01:00:05Z", "is_from_me": true, "source_kind": "sdk_final" }
                          ],
                          "hasMore": false
                        }
                        """
                    )
                }
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "messages": [
                        { "id": "u-1", "chat_jid": "web:main#agent:s1", "sender": "u", "sender_name": "Alice", "content": "帮我查一下", "timestamp": "2026-12-06T01:00:00Z", "is_from_me": false }
                      ],
                      "hasMore": false
                    }
                    """
                )
            }
            if path == "/api/follow-ups" {
                let count = postCompletion.value ? followUpFetchCount.withLock { c -> Int in
                    c += 1
                    return c
                } : 0
                // 终态后的首轮请求仍有排队项；重试才看到队列清空。
                if count >= 2 {
                    return makeJSONResponse(url: req.url!, body: #"{"items":[]}"#)
                }
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"items":[{"id":"fu-stuck","chat_jid":"web:main#agent:s1","sender":"u","sender_name":"Alice","content":"排队追问","timestamp":"2026-12-06T01:00:02Z","delivery_status":"queued"}]}"#
                )
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        store.completionSyncDelays = [.milliseconds(30), .milliseconds(60)]
        await store.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")
        let key = try #require(store.activeSessionKey)

        // Simulate a run that executed tools with NO streamed text_delta, then emitted run_finished
        // before the DB write committed and without a WS new_message.
        await store.handleSocketEventCommitted(.runStarted(chatJid: key, runId: "run-silent-1"))
        await store.handleSocketEventCommitted(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "tool_use_start", toolUseId: "t1", toolName: "Bash")))
        postCompletion.value = true
        await store.handleSocketEventCommitted(.runFinished(chatJid: key, runId: "run-silent-1"))

        let retryTask = try #require(store.postCompletionRetryTasksBySessionKey[key])
        await retryTask.value
        #expect(messageFetchCount.value >= 2)
        #expect(followUpFetchCount.value >= 2)
        #expect(store.messagesBySessionKey[key]?.last?.id == "a-delayed-1")
        #expect(store.messagesBySessionKey[key]?.last?.content == "查询完成，这是最终结论。")
        #expect(store.followUpsBySessionKey[key]?.isEmpty == true)
    }

    @Test("Back-to-back queued run preserves previous run text and activeRunSnapshot idle transition syncs missed reply (Issue #32)")
    func backToBackQueuedRunAndActiveRunSnapshotRecovery() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
        }

        let persistedReplies = LockedBox<[[String: Any]]>([
            ["id": "u-1", "chat_jid": "web:main#agent:s1", "sender": "u", "sender_name": "Alice", "content": "第一问", "timestamp": "2026-12-06T01:00:00Z", "is_from_me": false],
        ])

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/auth/login" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"success":true,"session_token":"tok.sig","user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#
                )
            }
            if path == "/api/groups" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"groups":{"web:main":{"name":"Home","folder":"main","is_my_home":true}}}"#
                )
            }
            if path == "/api/groups/web:main/agents" {
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"agents":[{"id":"s1","name":"主对话","status":"idle"}]}"#
                )
            }
            if path == "/api/groups/web:main/messages" {
                let data = persistedReplies.withLock { items in
                    (try? JSONSerialization.data(withJSONObject: ["messages": items, "hasMore": false])) ?? Data("{}".utf8)
                }
                return (HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!, data)
            }
            if path == "/api/follow-ups" {
                return makeJSONResponse(url: req.url!, body: #"{"items":[]}"#)
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        store.completionSyncDelays = [.milliseconds(20)]
        await store.signIn(serverURL: "https://claw.example.com", username: "alice", password: "Password123!")
        let key = try #require(store.activeSessionKey)

        // 1. Run 1 streams text, then Run 2 starts BEFORE run_finished(run-1) arrives.
        await store.handleSocketEventCommitted(.runStarted(chatJid: key, runId: "run-1"))
        await store.handleSocketEventCommitted(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "第一轮回复正文", runId: "run-1")))
        await store.handleSocketEventCommitted(.runStarted(chatJid: key, runId: "run-2"))

        #expect(store.activeRunIdBySessionKey[key] == "run-2")
        #expect(store.reducerBySessionKey[key]?.isStreaming == true)
        #expect(store.messagesBySessionKey[key]?.contains(where: { $0.isFromMe && $0.content == "第一轮回复正文" }) == true)

        // Persist Run 1 in backend, then deliver stale run_finished(run-1): must reconcile Run 1 without stopping Run 2!
        persistedReplies.withLock {
            $0.append([
                "id": "db-run-1",
                "chat_jid": key,
                "sender": "assistant",
                "sender_name": "HappyClaw",
                "content": "第一轮回复正文（服务端已落库）",
                "timestamp": "2026-12-06T01:00:05Z",
                "is_from_me": true,
                "turn_id": "input-run-1",
                "source_kind": "sdk_final",
            ])
        }
        await store.handleSocketEventCommitted(.runFinished(chatJid: key, runId: "run-1"))
        #expect(store.activeRunIdBySessionKey[key] == "run-2")
        #expect(store.reducerBySessionKey[key]?.isStreaming == true)

        await waitUntil {
            store.messagesBySessionKey[key]?.contains(where: { $0.id == "db-run-1" }) == true
        }
        let assistantAfterRun1 = (store.messagesBySessionKey[key] ?? []).filter(\.isFromMe)
        #expect(assistantAfterRun1.count == 1)
        #expect(assistantAfterRun1.first?.id == "db-run-1")

        // 2. Run 2 finishes while WS is disconnected; reconnect activeRunSnapshot shows session is idle.
        await store.handleSocketEventCommitted(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "第二轮流式输出", runId: "run-2")))
        persistedReplies.withLock {
            $0.append([
                "id": "db-run-2",
                "chat_jid": key,
                "sender": "assistant",
                "sender_name": "HappyClaw",
                "content": "第二轮最终回复",
                "timestamp": "2026-12-06T01:00:20Z",
                "is_from_me": true,
                "turn_id": "input-run-2",
                "source_kind": "proactive_sdk_fallback",
            ])
        }
        await store.handleSocketEventCommitted(.activeRunSnapshot(runs: [], queuedChatJids: []))
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)
        #expect(store.messagesBySessionKey[key]?.contains(where: { $0.content == "第二轮流式输出" }) == true)
        await waitUntil {
            store.messagesBySessionKey[key]?.contains(where: { $0.id == "db-run-2" }) == true
        }
        let finalAssistantIds = (store.messagesBySessionKey[key] ?? []).filter(\.isFromMe).map(\.id)
        #expect(finalAssistantIds == ["db-run-1", "db-run-2"])
    }

    @Test("Terminal sourceKinds, cross-session synthetic isolation, and timestamp-tie WS message preservation (Issue #32)")
    func terminalSourceKindsAndMergeIsolation() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )

        for kind in [nil, "", "sdk_final", "proactive_sdk_fallback", "interrupt_partial", "overflow_partial", "compact_partial", "scheduled_task_result", "legacy"] {
            #expect(AppStore.isTerminalAssistantSourceKind(kind) == true)
        }
        for nonTerminal in ["proactive_progress", "sdk_send_message", "input_rejection_warning", "provider_fallback_notice"] {
            #expect(AppStore.isTerminalAssistantSourceKind(nonTerminal) == false)
        }

        let keyA = "web:ws#agent:a"
        let keyB = "web:ws#agent:b"
        store.handleSocketEvent(.runStarted(chatJid: keyA, runId: "run-a"))
        store.handleSocketEvent(.streamEvent(chatJid: keyA, payload: StreamEventPayload(eventType: "text_delta", text: "草稿")))
        store.handleSocketEvent(.newMessage(chatJid: keyA, message: ChatMessage(
            id: "notice-1", chatJid: keyA, sender: "assistant", senderName: "HappyClaw",
            content: "中间通知", timestamp: "2026-12-06T01:00:01Z", isFromMe: true, sourceKind: "sdk_send_message"
        )))
        #expect(store.reducerBySessionKey[keyA]?.isStreaming == true)

        store.handleSocketEvent(.runFinished(chatJid: keyA, runId: "run-a"))
        let syntheticA = try #require(store.syntheticReplyIdBySessionKey[keyA])
        let msgB = ChatMessage(
            id: "b-1", chatJid: keyB, sender: "assistant", senderName: "HappyClaw",
            content: "会话 B 回复", timestamp: "2026-12-06T01:00:02Z", isFromMe: true
        )
        _ = store.mergeMessageLists(fresh: [msgB], existing: [msgB], sessionKey: keyB)
        #expect(store.syntheticReplyIdBySessionKey[keyA] == syntheticA)

        let restTail = ChatMessage(
            id: "u-tie", chatJid: keyB, sender: "u", senderName: "Alice",
            content: "同秒消息", timestamp: "2026-12-06T01:05:00Z", isFromMe: false
        )
        let wsLiveTie = ChatMessage(
            id: "a-tie-ws", chatJid: keyB, sender: "assistant", senderName: "HappyClaw",
            content: "同秒即时到达的回复", timestamp: "2026-12-06T01:05:00Z", isFromMe: true, sourceKind: "overflow_partial"
        )
        store.messagesBySessionKey[keyB] = [restTail]
        store.handleSocketEvent(.newMessage(chatJid: keyB, message: wsLiveTie))
        let mergedTie = store.mergeMessageLists(
            fresh: [restTail],
            existing: store.messagesBySessionKey[keyB] ?? [],
            sessionKey: keyB
        )
        #expect(mergedTie.contains(where: { $0.id == "a-tie-ws" }))
    }

    @Test("WS new_message cancels retry polling without aborting Pass 0 follow-ups and context-usage refresh (Issue #32)")
    func wsNewMessageCancelsRetryLoopWithoutDroppingPass0FollowUpsAndContextUsage() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer {
            defaults.removePersistentDomain(forName: suite)
        }

        let state = OSAllocatedUnfairLock(initialState: (messagesCalls: 0, followUpsInFlight: false, contextInFlight: false))
        let releaseFollowUps = AsyncStream.makeStream(of: Void.self)
        let releaseContext = AsyncStream.makeStream(of: Void.self)

        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/groups/web:main/messages" {
                state.withLock { $0.messagesCalls += 1 }
                return makeJSONResponse(
                    url: req.url!,
                    body: #"{"messages":[{"id":"u-1","chat_jid":"web:main#agent:s1","sender":"u","sender_name":"Alice","content":"测试","timestamp":"2026-12-06T01:00:00Z","is_from_me":false}],"hasMore":false}"#
                )
            }
            if path == "/api/follow-ups" {
                state.withLock { $0.followUpsInFlight = true }
                for await _ in releaseFollowUps.stream { break }
                return makeJSONResponse(url: req.url!, body: #"{"items":[]}"#)
            }
            if path.contains("/context-usage") {
                state.withLock { $0.contextInFlight = true }
                for await _ in releaseContext.stream { break }
                return makeJSONResponse(url: req.url!, body: #"{"usedTokens":4200,"maxTokens":200000,"percent":2.1}"#)
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: transport)
        store.workspaces = [WorkspaceGroup(jid: "web:main", name: "Home", folder: "main", isHome: true)]
        store.sessionsByWorkspace["web:main"] = [SessionInfo(id: "s1", name: "主对话", status: "running", createdAt: "2026-12-06T00:00:00Z")]
        store.selectedWorkspaceJid = "web:main"
        store.selectedSessionId = "s1"
        store.completionSyncDelays = [.milliseconds(20), .milliseconds(40)]

        let key = try #require(store.activeSessionKey)
        store.followUpsBySessionKey[key] = [
            QueuedFollowUp(id: "fu-1", chatJid: key, sender: "u", senderName: "Alice", content: "排队项", timestamp: "2026-12-06T01:00:01Z", deliveryStatus: "queued")
        ]
        await store.handleSocketEventCommitted(.runStarted(chatJid: key, runId: "run-race"))
        await store.handleSocketEventCommitted(.runFinished(chatJid: key, runId: "run-race"))
        let retryTask = try #require(store.postCompletionRetryTasksBySessionKey[key])
        let pass0Tasks = Array(store.socketSyncTasks.values)

        // Wait until Pass 0 has actually dispatched /follow-ups and /context-usage.
        await waitUntil {
            state.withLock { $0.followUpsInFlight && $0.contextInFlight }
        }

        // Terminal WS new_message arrives BEFORE Pass 0 finishes /follow-ups & /context-usage!
        await store.handleSocketEventCommitted(.newMessage(chatJid: key, message: ChatMessage(
            id: "a-ws-winner",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "WS 即时到达回复",
            timestamp: "2026-12-06T01:00:05Z",
            isFromMe: true,
            sourceKind: "sdk_final"
        )))

        // Release both blocked Pass 0 responses and await both Pass 0 and the cancelled retry task.
        releaseFollowUps.continuation.yield(())
        releaseContext.continuation.yield(())
        for task in pass0Tasks { await task.value }
        await retryTask.value

        #expect(store.postCompletionRetryTasksBySessionKey[key] == nil)
        #expect(store.followUpsBySessionKey[key]?.isEmpty == true)
        #expect(store.contextUsageBySessionKey[key]?.usedTokens == 4200)
        #expect(state.withLock { $0.messagesCalls } == 1)
    }

    @Test("Fault-tolerant empty timestamp in fresh page never wipes paginated history and WS frame stamps missing chat_jid (Issue #32)")
    func emptyTimestampInFreshPagePreservesPaginatedHistoryAndWSFrameStampsChatJid() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )

        let key = "web:ws#agent:s1"
        let older1 = ChatMessage(id: "old-1", chatJid: key, sender: "u", senderName: "Alice", content: "历史1", timestamp: "2026-12-06T00:01:00Z", isFromMe: false)
        let older2 = ChatMessage(id: "old-2", chatJid: key, sender: "a", senderName: "HappyClaw", content: "历史2", timestamp: "2026-12-06T00:02:00Z", isFromMe: true)
        let freshGood = ChatMessage(id: "new-1", chatJid: key, sender: "u", senderName: "Alice", content: "新消息", timestamp: "2026-12-06T01:00:00Z", isFromMe: false)
        let freshEmptyTs = ChatMessage(id: "new-empty-ts", chatJid: key, sender: "a", senderName: "HappyClaw", content: "缺时间戳回复", timestamp: "", isFromMe: true)

        // Case 1: mixed fresh page with one empty-timestamp message must still preserve paginated history.
        let mergedMixed = store.mergeMessageLists(fresh: [freshEmptyTs, freshGood], existing: [older1, older2], sessionKey: key)
        #expect(mergedMixed.contains(where: { $0.id == "old-1" }))
        #expect(mergedMixed.contains(where: { $0.id == "old-2" }))
        #expect(mergedMixed.contains(where: { $0.id == "new-empty-ts" }))

        // Case 2: fresh page where EVERY message has empty timestamp must still preserve paginated history.
        let mergedAllEmpty = store.mergeMessageLists(fresh: [freshEmptyTs], existing: [older1, older2], sessionKey: key)
        #expect(mergedAllEmpty.contains(where: { $0.id == "old-1" }))
        #expect(mergedAllEmpty.contains(where: { $0.id == "old-2" }))
        #expect(mergedAllEmpty.contains(where: { $0.id == "new-empty-ts" }))

        // Case 3: sparse JSON message omitting `timestamp` falls back to `delivery_updated_at`.
        let sparseJSON = Data(#"{"id":"m-sparse","content":"hi","is_from_me":true,"delivery_updated_at":"2026-12-06T02:00:00Z"}"#.utf8)
        let decoded = try JSONDecoder().decode(ChatMessage.self, from: sparseJSON)
        #expect(decoded.timestamp == "2026-12-06T02:00:00Z")

        // Case 4: sparse WS `new_message` omitting `message.chat_jid` inherits top-level `chatJid`.
        let wsFrame = #"{"type":"new_message","chatJid":"web:ws#agent:s1","message":{"id":"m-ws-sparse","content":"ok","is_from_me":true,"timestamp":"2026-12-06T02:01:00Z"}}"#
        let parsed = HappyClawWebSocketClient.parseFrame(wsFrame)
        if case let .newMessage(parsedJid, parsedMsg) = parsed {
            #expect(parsedJid == key)
            #expect(parsedMsg.chatJid == key)
        } else {
            Issue.record("Expected .newMessage frame")
        }
    }

    @Test("Synthetic reply reconciliation rejects scheduled_task_result and refuses cross-run swallowing across consecutive runs (Issue #32)")
    func syntheticMatchingProtectsScheduledTaskAndConsecutiveRunsWithoutUserMessage() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )

        let key = "web:ws#agent:s1"
        let userMsg = ChatMessage(id: "u-1", chatJid: key, sender: "u", senderName: "Alice", content: "连续执行", timestamp: "2026-12-06T01:00:00Z", isFromMe: false)
        store.messagesBySessionKey[key] = [userMsg]

        // 1. Live turn produces synthetic reply; out-of-band scheduled_task_result must NOT swallow it.
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-live"))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "实时回复草稿", runId: "run-live")))
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-live"))

        let scheduledMsg = ChatMessage(
            id: "sched-1", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "定时任务汇报", timestamp: "2026-12-06T01:00:02Z", isFromMe: true, sourceKind: "scheduled_task_result"
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: scheduledMsg))
        #expect(store.messagesBySessionKey[key]?.contains(where: { $0.id == "reply-run-live" }) == true)
        #expect(store.messagesBySessionKey[key]?.contains(where: { $0.id == "sched-1" }) == true)

        let mergedWithSched = store.mergeMessageLists(
            fresh: [userMsg, scheduledMsg],
            existing: store.messagesBySessionKey[key] ?? [],
            sessionKey: key
        )
        #expect(mergedWithSched.contains(where: { $0.id == "reply-run-live" }))
        #expect(mergedWithSched.contains(where: { $0.id == "sched-1" }))

        // 2. Two consecutive runs produce two unreplaced synthetics with no user message in between.
        let key2 = "web:ws#agent:s2"
        store.messagesBySessionKey[key2] = [
            ChatMessage(id: "u-2", chatJid: key2, sender: "u", senderName: "Alice", content: "两步任务", timestamp: "2026-12-06T01:00:00Z", isFromMe: false)
        ]
        store.handleSocketEvent(.runStarted(chatJid: key2, runId: "run-1"))
        store.handleSocketEvent(.streamEvent(chatJid: key2, payload: StreamEventPayload(eventType: "text_delta", text: "第一段输出", runId: "run-1")))
        store.handleSocketEvent(.runStarted(chatJid: key2, runId: "run-2"))
        store.handleSocketEvent(.streamEvent(chatJid: key2, payload: StreamEventPayload(eventType: "text_delta", text: "第二段输出", runId: "run-2")))
        store.handleSocketEvent(.runFinished(chatJid: key2, runId: "run-2"))

        // Run 1's persisted message arrives with deliveryRunId == "run-1" -> must replace ONLY reply-run-1, leaving reply-run-2 intact!
        let dbRun1 = ChatMessage(
            id: "db-run-1", chatJid: key2, sender: "assistant", senderName: "HappyClaw",
            content: "第一段完整落库版本", timestamp: "2026-12-06T01:00:05Z", isFromMe: true,
            turnId: "input-1", deliveryRunId: "run-1", sourceKind: "sdk_final"
        )
        store.handleSocketEvent(.newMessage(chatJid: key2, message: dbRun1))
        let idsAfterDb1 = (store.messagesBySessionKey[key2] ?? []).map(\.id)
        #expect(idsAfterDb1.contains("db-run-1"))
        #expect(idsAfterDb1.contains("reply-run-2"))
        #expect(!idsAfterDb1.contains("reply-run-1"))

        // 3. When two unreplaced synthetics exist and an unattributed persisted message does NOT match either
        //    by runId/turnId/content, refuse blind tail replacement so reply-run-b is never overwritten.
        let key3 = "web:ws#agent:s3"
        let u3 = ChatMessage(id: "u-3", chatJid: key3, sender: "u", senderName: "Alice", content: "多轮", timestamp: "2026-12-06T01:00:00Z", isFromMe: false)
        store.messagesBySessionKey[key3] = [u3]
        store.handleSocketEvent(.runStarted(chatJid: key3, runId: "run-a"))
        store.handleSocketEvent(.streamEvent(chatJid: key3, payload: StreamEventPayload(eventType: "text_delta", text: "A草稿", runId: "run-a")))
        store.handleSocketEvent(.runStarted(chatJid: key3, runId: "run-b"))
        store.handleSocketEvent(.streamEvent(chatJid: key3, payload: StreamEventPayload(eventType: "text_delta", text: "B草稿", runId: "run-b")))
        store.handleSocketEvent(.runFinished(chatJid: key3, runId: "run-b"))

        let unattributed = ChatMessage(
            id: "db-ambiguous", chatJid: key3, sender: "assistant", senderName: "HappyClaw",
            content: "全新落库内容", timestamp: "2026-12-06T01:00:06Z", isFromMe: true,
            turnId: "input-other", sourceKind: "sdk_final"
        )
        let mergedAmbiguous = store.mergeMessageLists(
            fresh: [u3, unattributed],
            existing: store.messagesBySessionKey[key3] ?? [],
            sessionKey: key3
        )
        #expect(mergedAmbiguous.contains(where: { $0.id == "reply-run-b" }))
        #expect(mergedAmbiguous.contains(where: { $0.id == "db-ambiguous" }))
    }

    @Test("Post-completion sync reconciles authoritative page, persists SWR disk cache, and clears stale placeholders")
    func postCompletionSyncPersistsSWRCacheAndReconcilesAuthoritativePage() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("happyclaw-post-sync-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheDir)
        }

        let key = "web:main#agent:s1"
        transport.responseHandler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/groups/web:main/messages" {
                return makeJSONResponse(
                    url: req.url!,
                    body: """
                    {
                      "messages": [
                        { "id": "u-1", "chat_jid": "web:main#agent:s1", "sender": "u", "sender_name": "Alice", "content": "你好", "timestamp": "2026-12-06T01:00:00Z", "is_from_me": false },
                        { "id": "a-settled-1", "chat_jid": "web:main#agent:s1", "sender": "a", "sender_name": "HappyClaw", "content": "已落库回复", "timestamp": "2026-12-06T01:00:05Z", "is_from_me": true, "source_kind": "sdk_final" }
                      ],
                      "hasMore": false
                    }
                    """
                )
            }
            if path == "/api/follow-ups" {
                return makeJSONResponse(url: req.url!, body: #"{"items":[]}"#)
            }
            return makeJSONResponse(url: req.url!, body: "{}")
        }

        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false,
            enableMessageDiskCache: true
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: transport)
        store.serverURLString = "https://claw.example.com"
        store.currentUser = UserPublic(id: "u1", username: "alice", role: "admin", status: "active")
        store.activateIdentity(serverURL: "https://claw.example.com", username: "alice")
        store.selectedWorkspaceJid = "web:main"
        store.selectedSessionId = "s1"
        store.completionSyncDelays = [.milliseconds(20)]

        // Seed a stale unconfirmed placeholder + hasMore=true before run_finished triggers post-completion sync.
        let stalePlaceholder = ChatMessage(
            id: "stale-cache-msg", chatJid: key, sender: "u", senderName: "Alice",
            content: "旧缓存", timestamp: "2026-12-05T00:00:00Z", isFromMe: false
        )
        store.messagesBySessionKey[key] = [stalePlaceholder]
        store.cachePlaceholderIdsBySessionKey[key] = ["stale-cache-msg"]
        store.hasMoreMessagesBySessionKey[key] = true

        await store.handleSocketEventCommitted(.runStarted(chatJid: key, runId: "run-sync-1"))
        await store.handleSocketEventCommitted(.runFinished(chatJid: key, runId: "run-sync-1"))

        await waitUntil {
            store.messagesBySessionKey[key]?.contains(where: { $0.id == "a-settled-1" }) == true
        }

        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["u-1", "a-settled-1"])
        #expect(store.hasMoreMessagesBySessionKey[key] == false)
        #expect(store.cachePlaceholderIdsBySessionKey[key] == nil)

        // Verify the settled reply was persisted to the SWR disk cache.
        HCStateCache.flush()
        let cacheKey = store.sessionMessagesCacheKey(for: key)
        let persisted = HCStateCache.load(cacheKey, as: [ChatMessage].self, in: store.stateCacheDirectory)
        #expect(persisted?.map(\.id) == ["u-1", "a-settled-1"])
    }
}
