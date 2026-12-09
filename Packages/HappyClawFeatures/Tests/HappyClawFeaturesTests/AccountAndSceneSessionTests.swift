import Foundation
import HappyClawCore
import HappyClawDemo
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

private final class SessionTestCredentials: CredentialStoring, @unchecked Sendable {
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

private struct DeferredRestoreCredentials: CredentialStoring {
    let credentials: ServerCredentials
    var hasProtectedCredentials: Bool { true }

    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func load(authenticationContext: AnyObject?) -> ServerCredentials? {
        authenticationContext == nil ? nil : credentials
    }
    func loadUnprotected() -> ServerCredentials? { nil }
    func clear() {}
}

private actor AsyncGate {
    private var started = false
    private var startWaiter: CheckedContinuation<Void, Never>?
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func signalStartedAndWait() async {
        started = true
        startWaiter?.resume()
        startWaiter = nil
        if released { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiter = $0 }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
            waiter.resume()
        }
    }
}

private final class SessionTestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 10_000)

    var now: Date { lock.withLock { current } }
    func advance(by seconds: TimeInterval) { lock.withLock { current = current.addingTimeInterval(seconds) } }
}

private final class LockedRequestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []

    func record(_ path: String) {
        lock.withLock { paths.append(path) }
    }

    var allPaths: [String] { lock.withLock { paths } }
    var count: Int { lock.withLock { paths.count } }
}

@Suite("AccountSession, SceneSession & SceneRegistry (#82 / #140)", .timeLimit(.minutes(1)))
@MainActor
struct AccountAndSceneSessionTests {
    private func makeEnvironment(
        keychain: SessionTestCredentials = SessionTestCredentials(),
        transport: (any HTTPTransport)? = nil,
        clock: SessionTestClock = SessionTestClock(),
        tempRoot: URL? = nil
    ) throws -> (env: AppEnvironment, defaults: UserDefaults, suite: String) {
        let suite = "io.happyclaw.tests.account-session.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let cacheDir = tempRoot?.appendingPathComponent("cache", isDirectory: true)
        let outboxDir = tempRoot?.appendingPathComponent("outbox", isDirectory: true)
        let env = AppEnvironment(
            keychain: keychain,
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheDir,
            outboxDirectory: outboxDir,
            now: { clock.now },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        return (env, defaults, suite)
    }

    @Test("解锁后的冷启动恢复绑定账号与窗口，只回填该账号的智能体缓存")
    func deferredRestoreHydratesOnlySavedAccountAgentDirectory() async throws {
        let suite = "hc-deferred-restore-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            HCStateCache.flush()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheRoot)
        }

        let server = "https://claw.example.com"
        let savedCache = cacheRoot.appendingPathComponent(AppStore.namespace(serverURL: server, username: "saved"))
        let otherCache = cacheRoot.appendingPathComponent(AppStore.namespace(serverURL: server, username: "other"))
        HCStateCache.saveSync("workspaces", value: [WorkspaceGroup(jid: "web:cached", name: "缓存工作区",
                                                                     folder: "cached", isMyHome: false)], in: savedCache)
        HCStateCache.saveSync("agent_profiles", value: [AgentProfile(id: "saved", name: "当前账号")], in: savedCache)
        HCStateCache.saveSync("agent_profiles", value: [AgentProfile(id: "other", name: "其他账号")], in: otherCache)

        let paths = LockedBox<[String]>([])
        let transport = StubHTTPTransport { request in
            paths.withLock { $0.append(request.url?.path ?? "") }
            throw URLError(.notConnectedToInternet)
        }
        let env = AppEnvironment(
            keychain: DeferredRestoreCredentials(credentials: ServerCredentials(serverURL: server, username: "saved", sessionToken: "fixture")),
            userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
            stateCacheDirectory: cacheRoot, autoRestore: true, enableWebSocket: false,
            registerAsActive: false, wireSystemServices: false
        )
        let first = env.makeSceneSession()
        let second = env.makeSceneSession()
        #expect(env.currentSession == nil)
        #expect(first.accountSession == nil)
        #expect(paths.value.isEmpty)

        let context = HCAuthContextBox(NSObject())
        let restore = try #require(env.restoreSavedAccountSession(authenticationContext: context))
        let account = try #require(env.currentSession)
        #expect(account.state == .restoring)
        #expect(first.accountSession === account)
        #expect(second.accountSession === account)
        #expect(env.restoreSavedAccountSession(authenticationContext: context) == nil)
        await restore.value

        #expect(env.currentSession === account)
        #expect(account.store.connectionState == .connected(demo: false))
        #expect(account.agentProfiles.map(\.id) == ["saved"])
        #expect(paths.value.contains("/api/auth/me"))
        #expect(!paths.value.contains("/api/agent-profiles"))
        #expect(HCStateCache.load("agent_profiles", as: [AgentProfile].self, in: otherCache)?.map(\.id) == ["other"])
        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("Sign-out and account switch drain old AccountTaskScope to 0 and prevent late in-flight responses from polluting the new AccountSession")
    func closeDrainsTaskScopeAndIsolatesInFlightRequests() async throws {
        let gate = AsyncGate()
        let transport = ClosureHTTPTransport { request in
            if request.url?.path == "/api/groups" {
                await gate.signalStartedAndWait()
                let body = #"{"groups":[{"jid":"web:stale","name":"Stale Workspace","folder":"stale"}]}"#
                return (
                    Data(body.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            return (
                Data(#"{"success":true}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        let (env, defaults, suite) = try makeEnvironment(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }

        let (_, sessionA) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://a.example",
            username: "alice"
        )
        sessionA.store.apiClient = sessionA.store.makeAPIClient(
            baseURL: URL(string: "https://a.example")!,
            sessionToken: "tok-a"
        )
        sessionA.store.connectionState = .connected(demo: false)

        // Start a cancellable background worker owned by sessionA's AccountTaskScope.
        let workerGate = AsyncGate()
        sessionA.taskScope.spawnKeyed("bg-worker") {
            await workerGate.signalStartedAndWait()
        }
        // Start an external in-flight REST request whose transport response will land AFTER switch.
        let inFlightRefresh = Task { await sessionA.store.refreshWorkspaces() }
        await gate.waitUntilStarted()

        // Also spawn a cooperative cancellable task to confirm cancelAllAndWait drains activeTaskCount to 0.
        let cancellableStarted = AsyncGate()
        sessionA.taskScope.spawnKeyed("cooperative-sync") {
            await withTaskCancellationHandler {
                await cancellableStarted.signalStartedAndWait()
            } onCancel: {
                Task { await cancellableStarted.release() }
            }
        }
        await cancellableStarted.waitUntilStarted()
        await workerGate.waitUntilStarted()
        #expect(sessionA.taskScope.activeTaskCount == 2)

        // Switch to account B while A's request is still in flight.
        await workerGate.release()
        let (previousClose, sessionB) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://b.example",
            username: "bob"
        )
        sessionB.store.connectionState = .connected(demo: false)
        sessionB.store.workspaces = [
            WorkspaceGroup(jid: "web:bob", name: "Bob Workspace", folder: "bob")
        ]

        await previousClose?.value
        #expect(sessionA.state == .closed)
        #expect(sessionA.taskScope.isClosed)
        #expect(sessionA.taskScope.activeTaskCount == 0)

        // Release A's late HTTP response and verify neither sessionB nor sessionA's cleared state is polluted.
        await gate.release()
        await inFlightRefresh.value

        #expect(env.currentSession === sessionB)
        #expect(sessionB.store.workspaces.map(\.jid) == ["web:bob"])
        #expect(sessionA.store.workspaces.isEmpty)
    }

    @Test("Account switch A -> B -> A yields distinct AccountSessionIDs and honors switch/expired/signOut retention semantics")
    func accountSwitchABAAndCloseReasons() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-aba-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let accountsRoot = tempRoot.appendingPathComponent("accounts", isDirectory: true)
        let keychain = SessionTestCredentials(
            ServerCredentials(serverURL: "https://a.example", username: "alice", sessionToken: "tok-a")
        )
        let (env, defaults, suite) = try makeEnvironment(keychain: keychain, tempRoot: tempRoot)
        defer { defaults.removePersistentDomain(forName: suite) }

        let accountA = try AccountIdentityKey(serverURL: "https://a.example", userId: "alice")
        let accountB = try AccountIdentityKey(serverURL: "https://b.example", userId: "bob")

        // 1. Account A with LocalStore + outbox + read anchor + draft.
        let localA1 = try LocalStore.open(account: accountA, rootDirectory: accountsRoot)
        let (_, sessionA1) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://a.example",
            username: "alice",
            localStore: localA1
        )
        let subtreeA1 = env.rootSubtreeID
        sessionA1.store.activateIdentity(serverURL: "https://a.example", username: "alice")
        sessionA1.store.rememberReadAnchor("msg-a1", for: "web:home#agent:s1")
        let pendingA = PendingOutgoingMessage(
            id: "outbox-a1",
            sessionKey: "web:home#agent:s1",
            content: "pending from A",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-09T00:00:00Z",
            isSending: false
        )
        sessionA1.store.pendingOutgoing[pendingA.id] = pendingA
        #expect(sessionA1.store.persistPendingOutbox())

        // 2. Switch A -> B (.switchAccount): A's LocalStore directory, outbox, and read anchors are preserved.
        let localB = try LocalStore.open(account: accountB, rootDirectory: accountsRoot)
        let (closeA1, sessionB) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://b.example",
            username: "bob",
            localStore: localB
        )
        await closeA1?.value
        let subtreeB = env.rootSubtreeID

        #expect(sessionA1.id != sessionB.id)
        #expect(subtreeA1 != subtreeB)
        #expect(localA1.isClosed)
        #expect(FileManager.default.fileExists(atPath: try #require(localA1.directoryURL?.path)))
        #expect(keychain.load() != nil)

        // 3. Expire B (.expired): credentials cleared, B's LocalStore directory and outbox preserved.
        sessionB.store.activateIdentity(serverURL: "https://b.example", username: "bob")
        let pendingB = PendingOutgoingMessage(
            id: "outbox-b1",
            sessionKey: "web:home#agent:s1",
            content: "pending from B",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-09T00:01:00Z",
            isSending: false
        )
        sessionB.store.pendingOutgoing[pendingB.id] = pendingB
        #expect(sessionB.store.persistPendingOutbox())
        let outboxDirB = try #require(sessionB.store.outboxDirectory)

        await env.closeCurrentSession(reason: .expired, authError: "会话过期")?.value
        #expect(env.currentSession == nil)
        #expect(env.signedOutStore.authError == "会话过期")
        #expect(keychain.load() == nil)
        #expect(localB.isClosed)
        #expect(FileManager.default.fileExists(atPath: try #require(localB.directoryURL?.path)))
        #expect(try HCMessageOutboxStore.load(in: outboxDirB).map(\.id) == ["outbox-b1"])

        // 4. Re-enter A (A -> B -> A): brand-new AccountSessionID & rootSubtreeID, preserved state restored.
        let localA2 = try LocalStore.open(account: accountA, rootDirectory: accountsRoot)
        let (_, sessionA2) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://a.example",
            username: "alice",
            localStore: localA2
        )
        let subtreeA2 = env.rootSubtreeID
        sessionA2.store.activateIdentity(serverURL: "https://a.example", username: "alice")
        sessionA2.store.loadPersistedOutbox()

        #expect(sessionA2.id != sessionA1.id)
        #expect(sessionA2.id != sessionB.id)
        #expect(subtreeA2 != subtreeA1)
        #expect(subtreeA2 != subtreeB)
        #expect(sessionA2.store.lastReadAnchorBySessionKey["web:home#agent:s1"]?.messageId == "msg-a1")
        #expect(sessionA2.store.pendingOutgoing["outbox-a1"]?.content == "pending from A")

        // 5. Explicit sign-out (.signOut(forceDiscardOutbox: true)): deletes A's directory, outbox, and anchors.
        let dirA = try #require(localA2.directoryURL)
        let outboxDirA = try #require(sessionA2.store.outboxDirectory)
        await env.closeCurrentSession(reason: .signOut(forceDiscardOutbox: true))?.value

        #expect(env.currentSession == nil)
        #expect(localA2.isClosed)
        #expect(!FileManager.default.fileExists(atPath: dirA.path))
        #expect(try HCMessageOutboxStore.load(in: outboxDirA).isEmpty)
    }

    @Test("Two SceneSessions share one AccountSession without cloning AppStore and keep selections isolated")
    func twoScenesShareAccountSessionWithoutClonedStore() async throws {
        let clock = SessionTestClock()
        let (env, defaults, suite) = try makeEnvironment(clock: clock)
        defer { defaults.removePersistentDomain(forName: suite) }

        let session = env.enterDemoSession()
        let sceneA = env.makeSceneSession(isMainWindow: true)
        let sceneB = env.makeSceneSession(isMainWindow: true)

        #expect(sceneA !== sceneB)
        #expect(sceneA.id != sceneB.id)
        #expect(sceneA.accountSession === session)
        #expect(sceneB.accountSession === session)
        #expect(sceneA.store === session.store)
        #expect(sceneB.store === session.store)

        let ws = try #require(session.store.workspaces.first)
        let sessions = try #require(session.store.sessionsByWorkspace[ws.jid])
        #expect(sessions.count >= 2)
        let first = sessions[0]
        let second = sessions[1]

        sceneA.updatePhase(.active)
        clock.advance(by: 1)
        sceneB.updatePhase(.active)

        await sceneA.selectSession(workspaceJid: ws.jid, sessionId: first.id, loadContent: false)
        await sceneB.selectSession(workspaceJid: ws.jid, sessionId: second.id, loadContent: false)

        let key1 = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: first.id)
        let key2 = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: second.id)

        #expect(sceneA.activeSessionKey == key1)
        #expect(sceneB.activeSessionKey == key2)
        #expect(env.sceneRegistry.visibleSessionKeys == [key1, key2])

        // Composer drafts, attachments, quoted reply, and inspector stay isolated per window.
        sceneA.composerText = "窗口 A 的草稿"
        sceneA.composerAttachments = [OutgoingImageAttachment(data: "aA==")]
        sceneA.inspectorPresented = true
        sceneB.composerText = "窗口 B 的草稿"
        #expect(sceneA.composerText == "窗口 A 的草稿")
        #expect(sceneB.composerText == "窗口 B 的草稿")
        #expect(sceneA.composerAttachments.count == 1)
        #expect(sceneB.composerAttachments.isEmpty)
        #expect(sceneA.inspectorPresented)
        #expect(!sceneB.inspectorPresented)

        // Routing to key1 targets sceneA (Tier 1) even though sceneB activated later.
        #expect(env.sceneRegistry.resolveTargetScene(for: key1) == .existingSessionScene(sceneA.id))
        // Routing to an unopened session targets sceneB (Tier 2, most recently active).
        #expect(env.sceneRegistry.resolveTargetScene(for: "web:other#agent:s9") == .mostRecentlyActiveScene(sceneB.id))

        // Signing out rebinds both scenes synchronously and clears visible sessions, drafts, and inspector.
        await env.closeCurrentSession(reason: .cancelled)?.value
        #expect(sceneA.accountSession == nil)
        #expect(sceneB.accountSession == nil)
        #expect(sceneA.activeSessionKey == nil)
        #expect(sceneB.activeSessionKey == nil)
        #expect(sceneA.composerText.isEmpty && sceneB.composerText.isEmpty)
        #expect(sceneA.composerAttachments.isEmpty && sceneB.composerAttachments.isEmpty)
        #expect(!sceneA.inspectorPresented && !sceneB.inspectorPresented)
        #expect(env.sceneRegistry.visibleSessionKeys.isEmpty)
    }

    @Test("Multi-window foreground resume via SceneRegistry fires once for the union of visible sessions, and push tap from background does not duplicate REST fetch")
    func multiWindowResumeAndPushTapAvoidsDuplicateFetch() async throws {
        let clock = SessionTestClock()
        let requestLog = LockedRequestCounter()
        let transport = ClosureHTTPTransport { request in
            let path = request.url?.path ?? ""
            requestLog.record(request.url?.absoluteString ?? path)
            if path.hasSuffix("/messages") {
                return (
                    Data(#"{"messages":[],"hasMore":false}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            if path.hasSuffix("/follow-ups") {
                return (
                    Data(#"{"items":[]}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            if path.hasSuffix("/context-usage") {
                return (
                    Data(#"{"usedTokens":10,"maxTokens":100}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            return (
                Data(#"{"groups":[],"sessions":[],"items":[]}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }

        let (env, defaults, suite) = try makeEnvironment(transport: transport, clock: clock)
        defer { defaults.removePersistentDomain(forName: suite) }

        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://resume.example",
            username: "alice"
        )
        session.store.apiClient = session.store.makeAPIClient(
            baseURL: URL(string: "https://resume.example")!,
            sessionToken: "tok"
        )
        session.store.connectionState = .connected(demo: false)
        session.store.workspaces = [WorkspaceGroup(jid: "web:w1", name: "W1", folder: "w1")]
        session.store.sessionsByWorkspace["web:w1"] = [
            SessionInfo(id: "s1", name: "S1", status: "idle", createdAt: "2026-12-09T00:00:00Z"),
            SessionInfo(id: "s2", name: "S2", status: "idle", createdAt: "2026-12-09T00:00:01Z")
        ]

        let sceneA = env.makeSceneSession(isMainWindow: true)
        let sceneB = env.makeSceneSession(isMainWindow: true)
        sceneA.updatePhase(.active)
        sceneB.updatePhase(.active)
        await sceneA.selectSession(workspaceJid: "web:w1", sessionId: "s1", loadContent: false)
        await sceneB.selectSession(workspaceJid: "web:w1", sessionId: "s2", loadContent: false)

        // Only one window backgrounding must NOT suspend or trigger resync.
        sceneA.updatePhase(.background)
        #expect(!env.sceneRegistry.isAppSuspended)
        #expect(session.resume.resyncCount == 0)

        // Inactive -> active bounce on sceneB must NOT trigger resync.
        sceneB.updatePhase(.inactive)
        sceneB.updatePhase(.active)
        #expect(session.resume.resyncCount == 0)

        // Both windows reach background -> app suspends.
        sceneB.updatePhase(.background)
        #expect(env.sceneRegistry.isAppSuspended)

        // Notification tap arrives while suspended -> deferred (0 REST calls fired yet).
        let beforeTapCount = requestLog.count
        await env.handlePushDeepLink(PushDeepLinkTarget(workspaceJid: "web:w1", sessionId: "s2"))
        #expect(requestLog.count == beforeTapCount)
        #expect(env.sceneRegistry.pendingRoute == .session(workspace: "web:w1", id: "s2"))

        // Scene A returns to active -> adopts pending route s2 BEFORE folding `.resumed`,
        // running exactly ONE resync without a redundant `loadSessionContent`.
        clock.advance(by: 5)
        sceneA.updatePhase(.active)
        await session.resume.resyncTask?.value

        #expect(sceneA.selectedSessionId == "s2")
        #expect(env.sceneRegistry.pendingRoute == nil)
        #expect(session.resume.resyncCount == 1)
        let contextFetchesForS2 = requestLog.allPaths.filter { $0.contains("s2") && $0.contains("/context-usage") }
        let followUpFetchesForS2 = requestLog.allPaths.filter { $0.contains("s2") && $0.contains("/follow-ups") }
        let hydrateFetches = requestLog.allPaths.filter { $0.contains("/hydrate") }
        #expect(contextFetchesForS2.count == 1)
        #expect(followUpFetchesForS2.count == 1)
        #expect(hydrateFetches.isEmpty)
    }

    @Test("Deferred route from Account A is discarded on account switch and never lands on Account B")
    func deferredRouteFromAccountADoesNotLeakToAccountB() async throws {
        let clock = SessionTestClock()
        let (env, defaults, suite) = try makeEnvironment(clock: clock)
        defer { defaults.removePersistentDomain(forName: suite) }

        let (_, sessionA) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://a.example",
            username: "alice"
        )
        sessionA.store.connectionState = .connected(demo: false)
        sessionA.store.workspaces = [WorkspaceGroup(jid: "web:a", name: "Alice WS", folder: "a")]
        sessionA.store.sessionsByWorkspace["web:a"] = [
            SessionInfo(id: "sA", name: "Alice Chat", status: "idle", createdAt: "2026-12-09T00:00:00Z")
        ]

        let mainScene = env.makeSceneSession(isMainWindow: true)
        mainScene.updatePhase(.active)
        mainScene.updatePhase(.background)

        // Notification arrives while Account A is backgrounded -> deferred with accountSessionID == sessionA.id.
        await env.handlePushDeepLink(PushDeepLinkTarget(workspaceJid: "web:a", sessionId: "sA"))
        #expect(env.sceneRegistry.pendingRouteEntry == PendingSceneRoute(
            route: .session(workspace: "web:a", id: "sA"),
            accountSessionID: sessionA.id
        ))

        // Switch to Account B while still backgrounded.
        let (closeA, sessionB) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://b.example",
            username: "bob"
        )
        await closeA?.value
        sessionB.store.connectionState = .connected(demo: false)
        sessionB.store.workspaces = [WorkspaceGroup(jid: "web:b", name: "Bob WS", folder: "b")]
        sessionB.store.sessionsByWorkspace["web:b"] = [
            SessionInfo(id: "sB", name: "Bob Chat", status: "idle", createdAt: "2026-12-09T00:00:00Z")
        ]

        #expect(env.sceneRegistry.pendingRouteEntry == nil)

        // Activating the main window under Account B must NOT apply Account A's workspace/session.
        clock.advance(by: 3)
        mainScene.updatePhase(.active)
        #expect(mainScene.selectedWorkspaceJid == nil)
        #expect(mainScene.selectedSessionId == nil)
        #expect(sessionB.store.selectedWorkspaceJid == nil)
        #expect(sessionB.store.selectedSessionId == nil)
    }

    @Test("Notification route received while signed out is consumed immediately after login without a background round-trip")
    func signedOutNotificationRouteConsumedImmediatelyAfterLogin() async throws {
        let clock = SessionTestClock()
        let transport = ClosureHTTPTransport { request in
            let path = request.url?.path ?? ""
            if path == "/api/groups" {
                let body = """
                {
                  "groups": {
                    "web:w1": {"name": "Work", "folder": "w1", "is_my_home": true}
                  },
                  "sessions_by_group": {
                    "web:w1": [
                      {"id": "s1", "name": "First", "status": "idle", "createdAt": "2026-12-09T00:00:00Z"},
                      {"id": "s2", "name": "Notified", "status": "idle", "createdAt": "2026-12-09T00:01:00Z"}
                    ]
                  }
                }
                """
                return (
                    Data(body.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            if path.hasSuffix("/agents") {
                let body = """
                {
                  "agents": [
                    {"id": "s1", "name": "First", "status": "idle", "createdAt": "2026-12-09T00:00:00Z"},
                    {"id": "s2", "name": "Notified", "status": "idle", "createdAt": "2026-12-09T00:01:00Z"}
                  ]
                }
                """
                return (
                    Data(body.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            if path.hasSuffix("/messages") {
                return (
                    Data(#"{"messages":[],"hasMore":false}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            if path.hasSuffix("/follow-ups") {
                return (
                    Data(#"{"items":[]}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            return (
                Data(#"{"items":[],"groups":[],"agents":[]}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        let (env, defaults, suite) = try makeEnvironment(transport: transport, clock: clock)
        defer { defaults.removePersistentDomain(forName: suite) }

        let mainScene = env.makeSceneSession(isMainWindow: true)
        mainScene.updatePhase(.active)
        #expect(env.currentSession == nil)

        // Tap a push notification while signed out -> parked with accountSessionID == nil.
        await env.handlePushDeepLink(PushDeepLinkTarget(workspaceJid: "web:w1", sessionId: "s2"))
        #expect(env.sceneRegistry.pendingRouteEntry == PendingSceneRoute(
            route: .session(workspace: "web:w1", id: "s2"),
            accountSessionID: nil
        ))

        // Sign in interactively -> pending signed-out route must be consumed immediately upon .live
        // without waiting for any background -> foreground cycle.
        let url = try #require(URL(string: "https://login.example"))
        let client = HappyClawAPIClient(baseURL: url, sessionToken: "tok-live", transport: transport)
        let user = UserPublic(id: "u1", username: "alice", displayName: "Alice", role: "admin")
        let committed = try await env.commitAuthenticatedSession(
            client: client,
            url: url,
            user: user,
            token: "tok-live"
        )

        #expect(committed)
        #expect(env.sceneRegistry.pendingRouteEntry == nil)
        #expect(mainScene.selectedWorkspaceJid == "web:w1")
        #expect(mainScene.selectedSessionId == "s2")
        #expect(mainScene.activeSessionKey == "web:w1#agent:s2")
    }

    @Test("AccountSession.close logs LocalStore finalization warnings and errors through HCDiagnosticSink instead of swallowing them")
    func localStoreFailureDuringCloseRecordsDiagnostic() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-diag-close-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tempRoot.path)
            try? FileManager.default.removeItem(at: tempRoot)
        }

        // Case 1: pending outbox blocks non-forced sign-out deletion -> warning diagnostic recorded.
        let account1 = try AccountIdentityKey(serverURL: "https://diag1.example", userId: "alice")
        let localStore1 = try LocalStore.open(account: account1, rootDirectory: tempRoot)
        try await localStore1.writer.enqueueOutbox(LocalOutboxEntry(
            clientMessageId: "cm1",
            sessionKey: "web:w1#agent:s1",
            content: "unsent",
            mode: .queue,
            timestamp: "2026-12-09T00:00:00Z"
        ))

        let (env, defaults, suite) = try makeEnvironment(tempRoot: tempRoot)
        defer { defaults.removePersistentDomain(forName: suite) }

        let (_, session1) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://diag1.example",
            username: "alice",
            localStore: localStore1
        )
        let capturedWarnings = LockedEvents()
        let closeTask1 = HCDiagnosticSink.withScopedHandler({ event in
            capturedWarnings.append(event)
        }) {
            session1.close(reason: .signOut(forceDiscardOutbox: false))
        }
        await closeTask1.value
        #expect(capturedWarnings.events.contains { $0.level == .warning && $0.title.contains("LocalStore") })

        // Case 2: filesystem error removing account directory -> error diagnostic recorded (never silently swallowed).
        let lockedRoot = tempRoot.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedRoot.path) }

        let account2 = try AccountIdentityKey(serverURL: "https://diag2.example", userId: "bob")
        let localStore2 = try LocalStore.open(account: account2, rootDirectory: lockedRoot)
        let (_, session2) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://diag2.example",
            username: "bob",
            localStore: localStore2
        )
        // Make parent read-only so `removeAccountDirectory` throws an error during forced sign-out.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lockedRoot.path)
        let capturedErrors = LockedEvents()
        let closeTask2 = HCDiagnosticSink.withScopedHandler({ event in
            capturedErrors.append(event)
        }) {
            session2.close(reason: .signOut(forceDiscardOutbox: true))
        }
        await closeTask2.value
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedRoot.path)

        #expect(capturedErrors.events.contains { $0.level == .error && $0.title.contains("LocalStore") })
    }

    @Test("Entering Demo from a signed-in real account unregisters APNs token, calls logout, clears credentials, and preserves durable outbox and LocalStore directory")
    func enteringDemoFromSignedInAccountRevokesServerSessionAndUnregistersAPNs() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-enter-demo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let accountsRoot = tempRoot.appendingPathComponent("accounts", isDirectory: true)
        let recorded = LockedCapturedRequests()
        let transport = ClosureHTTPTransport { request in
            let method = request.httpMethod ?? "GET"
            let path = request.url?.path ?? ""
            let bodyText = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            recorded.record(method: method, path: path, body: bodyText)
            return (
                Data(#"{"success":true}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }

        let keychain = SessionTestCredentials(
            ServerCredentials(serverURL: "https://real.example", username: "alice", sessionToken: "tok-real")
        )
        let (env, defaults, suite) = try makeEnvironment(
            keychain: keychain,
            transport: transport,
            tempRoot: tempRoot
        )
        defer { defaults.removePersistentDomain(forName: suite) }

        let account = try AccountIdentityKey(serverURL: "https://real.example", userId: "alice")
        let localStore = try LocalStore.open(account: account, rootDirectory: accountsRoot)
        let (_, realSession) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://real.example",
            username: "alice",
            localStore: localStore
        )
        realSession.store.apiClient = realSession.store.makeAPIClient(
            baseURL: URL(string: "https://real.example")!,
            sessionToken: "tok-real"
        )
        realSession.store.currentUser = UserPublic(id: "u-real", username: "alice", displayName: "Alice", role: "admin")
        realSession.store.connectionState = .connected(demo: false)
        realSession.store.activateIdentity(serverURL: "https://real.example", username: "alice")
        realSession.store.registeredAPNsToken = "aabbccdd00112233"
        realSession.store.rememberReadAnchor("msg-real-1", for: "web:home#agent:s1")

        let pending = PendingOutgoingMessage(
            id: "outbox-real-1",
            sessionKey: "web:home#agent:s1",
            content: "queued before demo",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-09T00:00:00Z",
            isSending: false
        )
        realSession.store.pendingOutgoing[pending.id] = pending
        #expect(realSession.store.persistPendingOutbox())
        let outboxDir = try #require(realSession.store.outboxDirectory)
        let accountDir = try #require(localStore.directoryURL)

        // Enter Demo from the signed-in real account.
        let demoSession = env.enterDemoSession()
        // Await the idempotent close task started by `enterDemoSession()`.
        await realSession.closeAndWait(reason: .enterDemo)

        #expect(realSession.state == .closed)
        #expect(env.currentSession === demoSession)
        #expect(demoSession.isEphemeral)

        // Old client must have unregistered APNs device token and logged out on the server.
        let snapshot = recorded.snapshot
        #expect(snapshot.contains {
            $0.method == "POST"
                && $0.path == "/api/push/apns/unregister"
                && $0.body.contains("aabbccdd00112233")
        })
        #expect(snapshot.contains { $0.method == "POST" && $0.path == "/api/auth/logout" })

        // Local credentials cleared; durable outbox, LocalStore directory, and read anchors preserved.
        #expect(keychain.load() == nil)
        #expect(localStore.isClosed)
        #expect(FileManager.default.fileExists(atPath: accountDir.path))
        #expect(try HCMessageOutboxStore.load(in: outboxDir).map(\.id) == ["outbox-real-1"])

        // Standalone AppStore.enterDemoMode() path must enforce the same server revocation contract.
        let standaloneRecorded = LockedCapturedRequests()
        let standaloneTransport = ClosureHTTPTransport { request in
            standaloneRecorded.record(
                method: request.httpMethod ?? "GET",
                path: request.url?.path ?? "",
                body: request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            )
            return (
                Data(#"{"success":true}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }
        let standaloneKeychain = SessionTestCredentials(
            ServerCredentials(serverURL: "https://solo.example", username: "bob", sessionToken: "tok-solo")
        )
        let standaloneOutbox = tempRoot.appendingPathComponent("solo-outbox", isDirectory: true)
        let standaloneStore = AppStore(
            keychain: standaloneKeychain,
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: standaloneTransport,
            outboxDirectory: standaloneOutbox,
            autoRestore: false,
            enableWebSocket: false
        )
        standaloneStore.apiClient = standaloneStore.makeAPIClient(
            baseURL: URL(string: "https://solo.example")!,
            sessionToken: "tok-solo"
        )
        standaloneStore.currentUser = UserPublic(id: "u-bob", username: "bob", displayName: "Bob", role: "member")
        standaloneStore.connectionState = .connected(demo: false)
        standaloneStore.activateIdentity(serverURL: "https://solo.example", username: "bob")
        standaloneStore.registeredAPNsToken = "ffeeddcc99887766"
        let soloPending = PendingOutgoingMessage(
            id: "outbox-solo-1",
            sessionKey: "web:home#agent:s1",
            content: "queued solo",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-09T00:02:00Z",
            isSending: false
        )
        standaloneStore.pendingOutgoing[soloPending.id] = soloPending
        #expect(standaloneStore.persistPendingOutbox())
        let soloOutboxDir = try #require(standaloneStore.outboxDirectory)

        standaloneStore.enterDemoMode()
        await standaloneStore.identityCleanupTask?.value

        let soloSnapshot = standaloneRecorded.snapshot
        #expect(soloSnapshot.contains {
            $0.method == "POST"
                && $0.path == "/api/push/apns/unregister"
                && $0.body.contains("ffeeddcc99887766")
        })
        #expect(soloSnapshot.contains { $0.method == "POST" && $0.path == "/api/auth/logout" })
        #expect(standaloneKeychain.load() == nil)
        #expect(try HCMessageOutboxStore.load(in: soloOutboxDir).map(\.id) == ["outbox-solo-1"])
    }

    @Test("ComposerVoiceDictation is isolated per SceneSession and cancelled across active scenes when AccountSession closes")
    func sceneVoiceDictationIsolatedAcrossWindowsAndCancelledOnSessionClose() async throws {
        let (env, defaults, suite) = try makeEnvironment()
        defer { defaults.removePersistentDomain(forName: suite) }

        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://voice.example",
            username: "alice"
        )
        session.store.connectionState = .connected(demo: false)
        session.store.workspaces = [
            WorkspaceGroup(jid: "web:ws1", name: "WS1", folder: "ws1"),
            WorkspaceGroup(jid: "web:ws2", name: "WS2", folder: "ws2"),
        ]
        session.store.sessionsByWorkspace["web:ws1"] = [
            SessionInfo(id: "s1", name: "S1", status: "idle", createdAt: "2026-12-09T00:00:00Z"),
            SessionInfo(id: "s2", name: "S2", status: "idle", createdAt: "2026-12-09T00:01:00Z"),
        ]
        session.store.sessionsByWorkspace["web:ws2"] = [
            SessionInfo(id: "s3", name: "S3", status: "idle", createdAt: "2026-12-09T00:02:00Z"),
        ]

        let sceneA = env.makeSceneSession(isMainWindow: true)
        let sceneB = env.makeSceneSession(isMainWindow: false)
        #expect(sceneA.voiceDictation !== sceneB.voiceDictation)

        _ = sceneA.applySessionSelection(workspaceJid: "web:ws1", sessionId: "s1", switchToChat: false)
        _ = sceneB.applySessionSelection(workspaceJid: "web:ws1", sessionId: "s2", switchToChat: false)

        // Window A is actively dictating while Window B switches session and workspace.
        sceneA.voiceDictation.state = .recording
        sceneA.voiceDictation.presentError("A 临时提示")

        sceneB.selectedSessionId = "s1"
        #expect(sceneA.voiceDictation.state == .recording)
        #expect(sceneA.voiceDictation.errorMessage == "A 临时提示")

        sceneB.selectedWorkspaceJid = "web:ws2"
        sceneB.selectedSessionId = "s3"
        #expect(sceneA.voiceDictation.state == .recording)
        #expect(sceneA.voiceDictation.errorMessage == "A 临时提示")

        _ = sceneB.applySessionSelection(workspaceJid: "web:ws1", sessionId: "s2", switchToChat: false)
        #expect(sceneA.voiceDictation.state == .recording)

        // Window B can independently dictate; Window A switching cancels only A's dictation.
        sceneB.voiceDictation.state = .recording
        sceneA.selectedSessionId = "s2"
        #expect(sceneA.voiceDictation.state == .idle)
        #expect(sceneA.voiceDictation.errorMessage == nil)
        #expect(sceneB.voiceDictation.state == .recording)

        // Switching Window A's workspace cancels only A, leaving B unaffected.
        sceneA.voiceDictation.state = .transcribing
        sceneA.selectedWorkspaceJid = "web:ws2"
        #expect(sceneA.voiceDictation.state == .idle)
        #expect(sceneB.voiceDictation.state == .recording)

        // Disconnecting Window B cancels only B.
        sceneA.voiceDictation.state = .recording
        sceneB.disconnect()
        #expect(sceneB.voiceDictation.state == .idle)
        #expect(sceneA.voiceDictation.state == .recording)

        // Closing the AccountSession cancels voice dictation on every remaining active SceneSession.
        let sceneC = env.makeSceneSession(isMainWindow: false)
        sceneC.voiceDictation.state = .transcribing
        await session.closeAndWait(reason: .signOut(forceDiscardOutbox: true))
        #expect(sceneA.voiceDictation.state == .idle)
        #expect(sceneC.voiceDictation.state == .idle)
    }

    @Test("SessionCloseTeardown.finishNetworkRevocation records APNs unregister and logout failures via HCDiagnosticSink without leaking tokens")
    func finishNetworkRevocationRecordsLogoutAndAPNsUnregisterErrorsWithoutLeakingTokens() async throws {
        let secretSessionToken = "secret-session-tok-999"
        let secretAPNsToken = "deadbeefcafebabe00112233"
        let recorded = LockedCapturedRequests()
        let transport = ClosureHTTPTransport { request in
            let path = request.url?.path ?? ""
            recorded.record(
                method: request.httpMethod ?? "GET",
                path: path,
                body: request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            )
            if path == "/api/push/apns/unregister" {
                return (
                    Data(#"{"error":"apns unregister rejected"}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
                )
            }
            if path == "/api/auth/logout" {
                return (
                    Data(#"{"error":"logout service unavailable"}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!
                )
            }
            return (
                Data(#"{"success":true}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }

        let keychain = SessionTestCredentials(
            ServerCredentials(serverURL: "https://revoke.example", username: "alice", sessionToken: secretSessionToken)
        )
        let (env, defaults, suite) = try makeEnvironment(keychain: keychain, transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }

        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://revoke.example",
            username: "alice"
        )
        session.store.apiClient = session.store.makeAPIClient(
            baseURL: URL(string: "https://revoke.example")!,
            sessionToken: secretSessionToken
        )
        session.store.currentUser = UserPublic(id: "u1", username: "alice", displayName: "Alice", role: "admin")
        session.store.connectionState = .connected(demo: false)
        session.store.registeredAPNsToken = secretAPNsToken

        let captured = LockedEvents()
        let closeTask = HCDiagnosticSink.withScopedHandler({ event in
            captured.append(event)
        }) {
            session.close(reason: .signOut(forceDiscardOutbox: true))
        }
        await closeTask.value

        #expect(session.state == .closed)
        let requests = recorded.snapshot
        #expect(requests.contains { $0.method == "POST" && $0.path == "/api/push/apns/unregister" })
        #expect(requests.contains { $0.method == "POST" && $0.path == "/api/auth/logout" })

        let events = captured.events
        let apnsEvent = events.first { $0.level == .warning && $0.title.contains("APNs") }
        let logoutEvent = events.first { $0.level == .warning && $0.title.contains("logout") }
        #expect(apnsEvent != nil)
        #expect(logoutEvent != nil)
        #expect(apnsEvent?.detail?.contains("apns unregister rejected") == true)
        #expect(logoutEvent?.detail?.contains("logout service unavailable") == true)

        for event in events {
            #expect(!event.title.contains(secretSessionToken))
            #expect(!event.title.contains(secretAPNsToken))
            #expect(event.detail?.contains(secretSessionToken) != true)
            #expect(event.detail?.contains(secretAPNsToken) != true)
        }
    }

    @Test("sendCurrentDraft does not hijack selection when user switches sessions while auto-creating a session")
    func sendCurrentDraftDoesNotHijackSelectionIfUserSwitchesWhileAutoCreatingSession() async throws {
        let createGate = AsyncGate()
        let recorded = LockedCapturedRequests()
        let transport = ClosureHTTPTransport { request in
            let method = request.httpMethod ?? "GET"
            let path = request.url?.path ?? ""
            let bodyText = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            recorded.record(method: method, path: path, body: bodyText)
            if method == "POST", path.hasSuffix("/sessions") {
                if path.contains("ws-empty") {
                    await createGate.signalStartedAndWait()
                    return (
                        Data(#"{"session":{"id":"s-auto-1","name":"新对话","status":"idle","created_at":"2026-12-09T00:00:00Z"}}"#.utf8),
                        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                    )
                }
                return (
                    Data(#"{"session":{"id":"s-auto-2","name":"新对话 2","status":"idle","created_at":"2026-12-09T00:01:00Z"}}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            if method == "POST", path == "/api/messages" {
                return (
                    Data(#"{"success":true,"messageId":"m-sent-1","timestamp":"2026-12-09T00:00:05Z"}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            return (
                Data(#"{"success":true}"#.utf8),
                HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-send-auto-create-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let (env, defaults, suite) = try makeEnvironment(transport: transport, tempRoot: tempRoot)
        defer { defaults.removePersistentDomain(forName: suite) }

        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://draft.example",
            username: "alice"
        )
        session.store.apiClient = session.store.makeAPIClient(
            baseURL: URL(string: "https://draft.example")!,
            sessionToken: "tok-draft"
        )
        session.store.activateIdentity(serverURL: "https://draft.example", username: "alice")
        session.store.currentUser = UserPublic(id: "u1", username: "alice", displayName: "Alice", role: "admin")
        session.store.connectionState = .connected(demo: false)
        session.store.workspaces = [
            WorkspaceGroup(jid: "web:ws-empty", name: "Empty WS", folder: "empty"),
            WorkspaceGroup(jid: "web:ws-other", name: "Other WS", folder: "other"),
            WorkspaceGroup(jid: "web:ws-stay", name: "Stay WS", folder: "stay"),
        ]
        session.store.sessionsByWorkspace["web:ws-empty"] = []
        session.store.sessionsByWorkspace["web:ws-other"] = [
            SessionInfo(id: "s-other", name: "Other Session", status: "idle", createdAt: "2026-12-09T00:00:00Z"),
        ]
        session.store.sessionsByWorkspace["web:ws-stay"] = []

        // Case 1: user switches away while createSession is in flight -> selection stays on the new choice,
        // user's draft in the new session is untouched, and the original message still delivers to s-auto-1.
        let scene = env.makeSceneSession(isMainWindow: true)
        scene.selectedWorkspaceJid = "web:ws-empty"
        scene.selectedSessionId = nil
        scene.composerText = "hello auto session"

        let sendTask = Task { @MainActor in
            await scene.sendCurrentDraft()
        }
        await createGate.waitUntilStarted()

        _ = scene.applySessionSelection(workspaceJid: "web:ws-other", sessionId: "s-other", switchToChat: false)
        scene.composerText = "draft in other session"

        await createGate.release()
        let delivered = await sendTask.value
        #expect(delivered == true)
        #expect(scene.selectedWorkspaceJid == "web:ws-other")
        #expect(scene.selectedSessionId == "s-other")
        #expect(scene.composerText == "draft in other session")

        let messagePost = recorded.snapshot.first { $0.method == "POST" && $0.path == "/api/messages" }
        #expect(messagePost != nil)
        #expect(messagePost?.body.contains("web:ws-empty") == true)
        #expect(messagePost?.body.contains("s-auto-1") == true)
        #expect(messagePost?.body.contains("hello auto session") == true)

        // Case 2: user stays put while createSession runs -> scene switches to the newly created session.
        let stayScene = env.makeSceneSession(isMainWindow: false)
        stayScene.selectedWorkspaceJid = "web:ws-stay"
        stayScene.selectedSessionId = nil
        stayScene.composerText = "stay here"

        let stayDelivered = await stayScene.sendCurrentDraft()
        #expect(stayDelivered == true)
        #expect(stayScene.selectedWorkspaceJid == "web:ws-stay")
        #expect(stayScene.selectedSessionId == "s-auto-2")
    }

    @Test("schedulePersistCachedMessages never writes account A messages to disk after AccountSession.close")
    func scheduledMessageCachePersistDoesNotWriteAfterAccountSessionClose() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-persist-after-close-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let (env, defaults, suite) = try makeEnvironment(tempRoot: tempRoot)
        defer { defaults.removePersistentDomain(forName: suite) }

        let sessionKey = "web:home#agent:s1"
        let (_, sessionA) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://acct-a.example",
            username: "alice"
        )
        sessionA.store.connectionState = .connected(demo: false)
        sessionA.store.activateIdentity(serverURL: "https://acct-a.example", username: "alice")
        let aliceCacheDir = try #require(sessionA.store.stateCacheDirectory)
        let aliceCacheKey = sessionA.store.sessionMessagesCacheKey(for: sessionKey)
        sessionA.store.messagesBySessionKey[sessionKey] = [
            ChatMessage(
                id: "m-alice-1",
                chatJid: sessionKey,
                sender: "u-alice",
                senderName: "Alice",
                content: "secret-from-alice",
                timestamp: "2026-12-09T00:00:00Z",
                isFromMe: false
            ),
        ]

        // Schedule a debounced disk persist on Account A, then immediately switch to Account B.
        sessionA.store.schedulePersistCachedMessages(for: sessionKey, delay: .milliseconds(25))
        let (closeTaskA, sessionB) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://acct-b.example",
            username: "bob"
        )
        await closeTaskA?.value

        #expect(sessionA.state == .closed)
        #expect(sessionA.taskScope.activeTaskCount == 0)
        #expect(sessionA.store.messageCachePersistTasks.isEmpty)

        // Even a late call to schedulePersistCachedMessages on the closed store must be a no-op.
        sessionA.store.schedulePersistCachedMessages(for: sessionKey, delay: .zero)
        await Task.yield()
        HCStateCache.flush()

        let aliceCachedAfterClose: [ChatMessage]? = HCStateCache.load(
            aliceCacheKey,
            as: [ChatMessage].self,
            in: aliceCacheDir
        )
        #expect(aliceCachedAfterClose == nil)

        // Account B persisting its own cache must contain only Bob's messages and zero Alice leakage.
        sessionB.store.connectionState = .connected(demo: false)
        sessionB.store.activateIdentity(serverURL: "https://acct-b.example", username: "bob")
        let bobCacheDir = try #require(sessionB.store.stateCacheDirectory)
        #expect(bobCacheDir != aliceCacheDir)
        let bobCacheKey = sessionB.store.sessionMessagesCacheKey(for: sessionKey)
        sessionB.store.messagesBySessionKey[sessionKey] = [
            ChatMessage(
                id: "m-bob-1",
                chatJid: sessionKey,
                sender: "u-bob",
                senderName: "Bob",
                content: "hello-from-bob",
                timestamp: "2026-12-09T00:01:00Z",
                isFromMe: false
            ),
        ]
        sessionB.store.persistCachedMessages(for: sessionKey)
        HCStateCache.flush()

        let bobLoaded: [ChatMessage]? = HCStateCache.load(bobCacheKey, as: [ChatMessage].self, in: bobCacheDir)
        #expect(bobLoaded?.map(\.content) == ["hello-from-bob"])
        if let urls = FileManager.default.enumerator(at: tempRoot, includingPropertiesForKeys: nil)?
            .allObjects.compactMap({ $0 as? URL }) {
            for fileURL in urls {
                let raw = (try? String(contentsOf: fileURL, encoding: .utf8)) ?? ""
                #expect(!raw.contains("secret-from-alice"))
            }
        }
    }
}

private struct CapturedHTTPRequest: Sendable {
    let method: String
    let path: String
    let body: String
}

private final class LockedCapturedRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [CapturedHTTPRequest] = []

    func record(method: String, path: String, body: String) {
        lock.withLock {
            requests.append(CapturedHTTPRequest(method: method, path: path, body: body))
        }
    }

    var snapshot: [CapturedHTTPRequest] {
        lock.withLock { requests }
    }
}

private final class LockedEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [HCDiagnosticEvent] = []
    func append(_ event: HCDiagnosticEvent) { lock.withLock { storage.append(event) } }
    var events: [HCDiagnosticEvent] { lock.withLock { storage } }
}
