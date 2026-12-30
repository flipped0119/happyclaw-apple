import Foundation
import HappyClawCore
import HappyClawDemo
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures
import HappyClawFeatureSupport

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
        tempRoot: URL? = nil,
        voiceRecordingHost: HCVoiceRecordingHost = HCVoiceRecordingHost()
    ) throws -> (env: AppEnvironment, defaults: UserDefaults, suite: String) {
        let suite = "io.happyclaw.tests.account-session.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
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
            voiceRecordingHost: voiceRecordingHost,
            registerAsActive: false,
            wireSystemServices: false
        )
        return (env, defaults, suite)
    }

    @Test("解锁后的冷启动恢复绑定账号与窗口，只回填该账号的智能体缓存")
    func deferredRestoreHydratesOnlySavedAccountAgentDirectory() async throws {
        let suite = "hc-deferred-restore-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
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
        sessionA1.store.reconcileAuthenticatedAccountUser(UserPublic(id: "u-a", username: "alice"))
        await sessionA1.store.ownership.verification?.value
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
        sessionB.store.reconcileAuthenticatedAccountUser(UserPublic(id: "u-b", username: "bob"))
        await sessionB.store.ownership.verification?.value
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
        sessionA2.store.reconcileAuthenticatedAccountUser(UserPublic(id: "u-a", username: "alice"))
        await sessionA2.store.ownership.verification?.value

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

    @Test("Images added before any session is selected survive the first session selection")
    func unkeyedComposerAttachmentsCarryIntoFirstSelectedSession() async throws {
        let clock = SessionTestClock()
        let (env, defaults, suite) = try makeEnvironment(clock: clock)
        defer { defaults.removePersistentDomain(forName: suite) }

        let session = env.enterDemoSession()
        let scene = env.makeSceneSession(isMainWindow: true)
        let ws = try #require(session.store.workspaces.first)
        let sessions = try #require(session.store.sessionsByWorkspace[ws.jid])
        #expect(sessions.count >= 2)

        scene.selectedWorkspaceJid = nil
        scene.selectedSessionId = nil
        let image = OutgoingImageAttachment(data: "aA==")
        scene.composerAttachments = [image]

        await scene.selectSession(workspaceJid: ws.jid, sessionId: sessions[0].id, loadContent: false)
        #expect(scene.composerAttachments == [image])

        // Once keyed, attachments stay with their session and do not leak into the next one.
        await scene.selectSession(workspaceJid: ws.jid, sessionId: sessions[1].id, loadContent: false)
        #expect(scene.composerAttachments.isEmpty)
        await scene.selectSession(workspaceJid: ws.jid, sessionId: sessions[0].id, loadContent: false)
        #expect(scene.composerAttachments == [image])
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
        let router = EventRouter()
        await router.attach(localStore: localStore1)
        try await router.commitOutboxUpsert(LocalOutboxEntry(
            clientMessageId: "cm1",
            sessionKey: "web:w1#agent:s1",
            content: "unsent",
            mode: .queue,
            timestamp: "2026-12-09T00:00:00Z"
        ))
        await router.drainPendingWrites()
        router.resetForAccountUserChange(temporaryStore: nil)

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
        realSession.store.connectionState = .connected(demo: false)
        realSession.store.activateIdentity(serverURL: "https://real.example", username: "alice")
        realSession.store.reconcileAuthenticatedAccountUser(UserPublic(id: "u-real", username: "alice", displayName: "Alice", role: "admin"))
        await realSession.store.ownership.verification?.value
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
        standaloneStore.connectionState = .connected(demo: false)
        standaloneStore.activateIdentity(serverURL: "https://solo.example", username: "bob")
        standaloneStore.reconcileAuthenticatedAccountUser(UserPublic(id: "u-bob", username: "bob", displayName: "Bob", role: "member"))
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

    @Test("Switching selectedTab away from chat cancels voiceDictation for that window only and aborts off-tab starts")
    func leavingChatSectionCancelsVoiceDictationAndBlocksOffTabStart() async throws {
        let permissionGate = AsyncGate()
        var permissionRequests = 0
        let host = HCVoiceRecordingHost(
            supportsSystemDictation: false,
            requestMicrophonePermission: {
                permissionRequests += 1
                await permissionGate.signalStartedAndWait()
                return true
            }
        )
        let (env, defaults, suite) = try makeEnvironment(voiceRecordingHost: host)
        defer { defaults.removePersistentDomain(forName: suite) }

        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://voice.example",
            username: "alice"
        )
        session.store.connectionState = .connected(demo: false)

        let sceneA = env.makeSceneSession(isMainWindow: true)
        let sceneB = env.makeSceneSession(isMainWindow: false)

        // Switching Window A out of chat cancels only A's recording; Window B keeps recording.
        sceneA.selectedTab = .chat
        sceneB.selectedTab = .chat
        sceneA.voiceDictation.state = .recording
        sceneB.voiceDictation.state = .recording

        sceneA.selectedTab = .agents
        #expect(sceneA.voiceDictation.state == .idle)
        #expect(sceneB.voiceDictation.state == .recording)

        // Switching to automations or platform cancels transcribing as well.
        sceneA.selectedTab = .chat
        sceneA.voiceDictation.state = .transcribing
        sceneA.selectedTab = .platform
        #expect(sceneA.voiceDictation.state == .idle)

        // Legacy `.workspaces` -> `.chat` redirect stays within the chat section and does not cancel.
        sceneA.selectedTab = .workspaces
        sceneA.voiceDictation.state = .recording
        sceneA.selectedTab = .chat
        #expect(sceneA.voiceDictation.state == .recording)
        sceneA.voiceDictation.cancel()

        // Starting dictation while not on the chat section is ignored before requesting permission.
        sceneA.selectedTab = .automations
        sceneA.voiceDictation.toggle(environment: env, scene: sceneA, currentText: "") { _ in }
        #expect(sceneA.voiceDictation.state == .idle)
        #expect(permissionRequests == 0)

        // Leaving chat while microphone permission is in flight cancels immediately and never resumes.
        sceneA.selectedTab = .chat
        sceneA.voiceDictation.toggle(environment: env, scene: sceneA, currentText: "") { _ in }
        await permissionGate.waitUntilStarted()
        #expect(sceneA.voiceDictation.state == .requestingPermission)
        #expect(permissionRequests == 1)

        sceneA.selectedTab = .platform
        #expect(sceneA.voiceDictation.state == .idle)

        await permissionGate.release()
        await Task.yield()
        #expect(sceneA.voiceDictation.state == .idle)
        #expect(sceneA.voiceDictation.errorMessage == nil)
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
        session.store.reconcileAuthenticatedAccountUser(UserPublic(id: "u1", username: "alice", displayName: "Alice", role: "admin"))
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

    @Test("Rebuilt scene after background discard restores last-active UserDefaults session synchronously before foreground resync")
    func rebuiltSceneRestoresLastActiveUserDefaultsSelectionBeforeForegroundResync() async throws {
        let clock = SessionTestClock()
        let recorded = LockedCapturedRequests()
        let resyncHydrateGate = AsyncGate()
        let transport = ClosureHTTPTransport { request in
            recorded.record(
                method: request.httpMethod ?? "GET",
                path: request.url?.path ?? "",
                body: request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            )
            let path = request.url?.path ?? ""
            if path.hasSuffix("/hydrate") {
                if path.contains("s2") {
                    await resyncHydrateGate.signalStartedAndWait()
                }
                return (
                    Data(#"{"messages":[],"hasMore":false,"followUps":[],"modelSelection":null,"contextUsage":null}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            if path.hasSuffix("/messages") {
                if path.contains("s2") {
                    await resyncHydrateGate.signalStartedAndWait()
                }
                return (
                    Data(#"{"messages":[],"hasMore":false}"#.utf8),
                    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            return (
                Data(#"{"groups":{},"sessions_by_group":{},"items":[]}"#.utf8),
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
        let store = session.store
        store.activateIdentity(serverURL: "https://resume.example", username: "alice")
        store.apiClient = store.makeAPIClient(baseURL: URL(string: "https://resume.example")!, sessionToken: "tok")
        store.currentUser = UserPublic(id: "u1", username: "alice", displayName: "Alice", role: "admin")
        store.connectionState = .connected(demo: false)
        store.workspaces = [
            WorkspaceGroup(jid: "web:ws1", name: "WS1", folder: "ws1", isMyHome: true),
            WorkspaceGroup(jid: "web:ws2", name: "WS2", folder: "ws2"),
        ]
        store.sessionsByWorkspace["web:ws1"] = [
            SessionInfo(id: "s1", name: "Initial", status: "idle", createdAt: "2026-12-09T00:00:00Z"),
        ]
        store.sessionsByWorkspace["web:ws2"] = [
            SessionInfo(id: "s2", name: "Switched", status: "idle", createdAt: "2026-12-09T00:01:00Z"),
        ]
        // Store still holds the initial bootstrap selection (ws1 / s1).
        store.selectedWorkspaceJid = "web:ws1"
        store.selectedSessionId = "s1"
        store.messagesBySessionKey["web:ws1#agent:s1"] = []
        store.messagesBySessionKey["web:ws2#agent:s2"] = []

        let scene1 = env.makeSceneSession(isMainWindow: true)
        scene1.seedSelectionSynchronouslyIfPossible()
        scene1.updatePhase(.active)
        #expect(scene1.selectedWorkspaceJid == "web:ws1")
        #expect(scene1.selectedSessionId == "s1")

        // User switches to ws2 / s2 inside scene1 (window-scoped: persists UserDefaults without mutating store.selectedSessionId).
        _ = scene1.applySessionSelection(workspaceJid: "web:ws2", sessionId: "s2", switchToChat: true)
        #expect(store.selectedWorkspaceJid == "web:ws1")
        #expect(store.selectedSessionId == "s1")

        // App enters background and iOS discards scene1.
        clock.advance(by: 5)
        scene1.updatePhase(.background)
        scene1.disconnect()
        #expect(env.sceneRegistry.visibleSessionKeys.isEmpty)

        // User taps the app icon: a fresh SceneSession mounts and runs HappyClawWindowContent's active hook.
        clock.advance(by: 10)
        let scene2 = env.makeSceneSession(isMainWindow: true)
        scene2.seedSelectionSynchronouslyIfPossible()
        #expect(scene2.selectedWorkspaceJid == "web:ws2")
        #expect(scene2.selectedSessionId == "s2")
        #expect(env.sceneRegistry.visibleSessionKeys == ["web:ws2#agent:s2"])

        scene2.updatePhase(.active)
        await resyncHydrateGate.waitUntilStarted()
        await resyncHydrateGate.release()

        let resyncPaths = recorded.snapshot.map(\.path)
        #expect(resyncPaths.contains { $0.contains("s2") })
        #expect(!resyncPaths.contains { $0.contains("s1") })
    }

    @Test("Cold-relaunch SWR provisional seed preserves page-2 saved session in UserDefaults and reconciles once live workspaces finish loading")
    func provisionalSWRCacheSeedPreservesPageTwoSavedSessionAndReconcilesOnLiveBootstrap() async throws {
        let (env, defaults, suite) = try makeEnvironment()
        defer { defaults.removePersistentDomain(forName: suite) }

        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://swr.example",
            username: "alice"
        )
        let store = session.store
        store.activateIdentity(serverURL: "https://swr.example", username: "alice")
        defaults.set("web:ws1", forKey: store.scopedDefaultsKey(AppStore.lastWorkspaceDefaultsKey))
        defaults.set("s-page2", forKey: store.scopedDefaultsKey(AppStore.lastSessionDefaultsKey))

        // Simulate cold-relaunch SWR cache hydration: only top-5 recent session `s-recent1` is in cache,
        // while `currentUser == nil` and `needsLiveBootstrapAfterCacheHydration == true`.
        store.connectionState = .connected(demo: false)
        store.needsLiveBootstrapAfterCacheHydration = true
        store.currentUser = nil
        store.workspaces = [WorkspaceGroup(jid: "web:ws1", name: "WS1", folder: "ws1", isMyHome: true)]
        store.sessionsByWorkspace["web:ws1"] = [
            SessionInfo(id: "s-recent1", name: "Recent 1", status: "idle", createdAt: "2026-12-09T00:05:00Z"),
        ]
        store.messagesBySessionKey["web:ws1#agent:s-recent1"] = []
        store.messagesBySessionKey["web:ws1#agent:s-page2"] = []

        let scene = env.makeSceneSession(isMainWindow: true)
        scene.seedSelectionSynchronouslyIfPossible()

        // Frame 1 mounts `s-recent1` provisionally, WITHOUT clobbering `s-page2` in UserDefaults.
        #expect(scene.selectedWorkspaceJid == "web:ws1")
        #expect(scene.selectedSessionId == "s-recent1")
        #expect(defaults.string(forKey: store.scopedDefaultsKey(AppStore.lastSessionDefaultsKey)) == "s-page2")

        // Live bootstrap finishes `refreshCurrentUser()` + `refreshWorkspaces()` (which paged in `s-page2`).
        store.currentUser = UserPublic(id: "u1", username: "alice", displayName: "Alice", role: "admin")
        store.sessionsByWorkspace["web:ws1"] = [
            SessionInfo(id: "s-recent1", name: "Recent 1", status: "idle", createdAt: "2026-12-09T00:05:00Z"),
            SessionInfo(id: "s-page2", name: "Older Page 2", status: "idle", createdAt: "2026-12-08T00:00:00Z"),
        ]
        store.selectedWorkspaceJid = "web:ws1"
        store.selectedSessionId = "s-page2"
        store.isLoadingSessions = false

        scene.seedSelectionSynchronouslyIfPossible()
        #expect(scene.selectedWorkspaceJid == "web:ws1")
        #expect(scene.selectedSessionId == "s-page2")
        #expect(scene.pendingOpenChatDetail == true)
        #expect(defaults.string(forKey: store.scopedDefaultsKey(AppStore.lastSessionDefaultsKey)) == "s-page2")

        // Also verify: if the user explicitly switched sessions during SWR hydration, live completion does not override them.
        let sceneExplicit = env.makeSceneSession(isMainWindow: false)
        store.currentUser = nil
        store.isLoadingSessions = true
        store.sessionsByWorkspace["web:ws1"] = [
            SessionInfo(id: "s-recent1", name: "Recent 1", status: "idle", createdAt: "2026-12-09T00:05:00Z"),
            SessionInfo(id: "s-explicit", name: "Explicit Pick", status: "idle", createdAt: "2026-12-09T00:04:00Z"),
        ]
        store.messagesBySessionKey["web:ws1#agent:s-explicit"] = []
        defaults.set("s-page2", forKey: store.scopedDefaultsKey(AppStore.lastSessionDefaultsKey))
        sceneExplicit.seedSelectionSynchronouslyIfPossible()
        #expect(sceneExplicit.selectedSessionId == "s-recent1")

        _ = sceneExplicit.applySessionSelection(workspaceJid: "web:ws1", sessionId: "s-explicit", switchToChat: false)
        store.currentUser = UserPublic(id: "u1", username: "alice", displayName: "Alice", role: "admin")
        store.isLoadingSessions = false
        store.selectedSessionId = "s-page2"
        sceneExplicit.seedSelectionSynchronouslyIfPossible()
        #expect(sceneExplicit.selectedSessionId == "s-explicit")
    }

    @Test("Zero-session workspace seeds workspace immediately, respects active new-session draft, and yields to pending system routes")
    func zeroSessionWorkspaceAndPendingRouteSeedingGuards() async throws {
        let (env, defaults, suite) = try makeEnvironment()
        defer { defaults.removePersistentDomain(forName: suite) }

        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://empty-ws.example",
            username: "alice"
        )
        let store = session.store
        store.activateIdentity(serverURL: "https://empty-ws.example", username: "alice")
        store.currentUser = UserPublic(id: "u1", username: "alice", displayName: "Alice", role: "admin")
        store.connectionState = .connected(demo: false)
        store.workspaces = [
            WorkspaceGroup(jid: "web:empty", name: "Empty", folder: "empty", isMyHome: true),
            WorkspaceGroup(jid: "web:other", name: "Other", folder: "other"),
        ]
        store.sessionsByWorkspace["web:empty"] = []
        store.sessionsByWorkspace["web:other"] = [
            SessionInfo(id: "s-deep", name: "Deep Link", status: "idle", createdAt: "2026-12-09T00:00:00Z"),
        ]
        store.messagesBySessionKey["web:empty#agent:s-first"] = []

        // Pending route on main window must prevent synchronous default seeding from hijacking the window first.
        env.sceneRegistry.enqueuePendingRoute(
            .session(workspace: "web:other", id: "s-deep"),
            accountSessionID: session.id
        )
        let mainScene = env.makeSceneSession(isMainWindow: true)
        mainScene.seedSelectionSynchronouslyIfPossible()
        #expect(mainScene.selectedWorkspaceJid == nil)
        #expect(mainScene.selectedSessionId == nil)

        // Clear the parked route -> 0-session workspace immediately seeds `selectedWorkspaceJid` & `expandedWorkspaces`.
        env.sceneRegistry.clearPendingRoute(matching: session.id)
        mainScene.seedSelectionSynchronouslyIfPossible()
        #expect(mainScene.selectedWorkspaceJid == "web:empty")
        #expect(mainScene.selectedSessionId == nil)
        #expect(mainScene.expandedWorkspaces.contains("web:empty"))

        // While user has the new-session sheet open (or draft text), arriving sessions must not clobber the draft.
        mainScene.newSessionWorkspaceJid = "web:empty"
        store.sessionsByWorkspace["web:empty"] = [
            SessionInfo(id: "s-first", name: "First Session", status: "idle", createdAt: "2026-12-09T00:01:00Z"),
        ]
        mainScene.seedSelectionSynchronouslyIfPossible()
        #expect(mainScene.selectedSessionId == nil)

        // Once the new-session sheet closes and composer is empty, synchronous seed upgrades to `s-first`.
        mainScene.newSessionWorkspaceJid = nil
        mainScene.seedSelectionSynchronouslyIfPossible()
        #expect(mainScene.selectedSessionId == "s-first")
    }

    @Test("Foreground workspace refresh preserves SceneSession UserDefaults selection and cold relaunch reconciles live hydrate over disk-cache placeholders")
    func foregroundWorkspaceRefreshPreservesSceneSelectionDefaultsAcrossColdRelaunch() async throws {
        let suite = "io.happyclaw.tests.cold-relaunch-selection.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        let cacheRoot = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let outboxRoot = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite)-outbox", isDirectory: true)
        defer {
            HCStateCache.flush()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheRoot)
            try? FileManager.default.removeItem(at: outboxRoot)
        }

        let clock = SessionTestClock()
        let keychain = SessionTestCredentials()
        let recorded = LockedCapturedRequests()
        let includeAwayMessage = LockedFlag()
        let relaunchMeGate = AsyncGate()

        let transport = ClosureHTTPTransport { request in
            let path = request.url?.path ?? ""
            recorded.record(method: request.httpMethod ?? "GET", path: path, body: "")
            let ok = { (json: String) in
                (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            if path == "/api/auth/me" {
                if includeAwayMessage.value {
                    await relaunchMeGate.signalStartedAndWait()
                }
                return ok(#"{"user":{"id":"u1","username":"alice","display_name":"Alice","role":"admin","status":"active"}}"#)
            }
            if path == "/api/groups" {
                return ok("""
                {
                  "groups": {
                    "web:ws1": {"name": "WS1", "folder": "ws1", "is_my_home": true},
                    "web:ws2": {"name": "WS2", "folder": "ws2", "is_my_home": false}
                  },
                  "sessions_by_group": {
                    "web:ws1": [{"id": "s1", "name": "Primary", "status": "idle", "created_at": "2026-12-09T00:00:00Z"}],
                    "web:ws2": [{"id": "s2", "name": "Secondary", "status": "idle", "created_at": "2026-12-09T00:01:00Z"}]
                  }
                }
                """)
            }
            if path.contains("ws2") && path.hasSuffix("/hydrate") {
                let messagesJSON: String
                if includeAwayMessage.value {
                    messagesJSON = """
                    [
                      {"id":"m-init","chat_jid":"web:ws2#agent:s2","sender":"assistant","sender_name":"HappyClaw","content":"S2-initial","timestamp":"2026-12-09T00:01:00Z","is_from_me":false},
                      {"id":"m-away","chat_jid":"web:ws2#agent:s2","sender":"assistant","sender_name":"HappyClaw","content":"S2-away-after-cold-relaunch","timestamp":"2026-12-09T00:05:00Z","is_from_me":false}
                    ]
                    """
                } else {
                    messagesJSON = """
                    [
                      {"id":"m-init","chat_jid":"web:ws2#agent:s2","sender":"assistant","sender_name":"HappyClaw","content":"S2-initial","timestamp":"2026-12-09T00:01:00Z","is_from_me":false}
                    ]
                    """
                }
                return ok(#"{"messages":\#(messagesJSON),"hasMore":false,"followUps":[],"modelSelection":null,"contextUsage":null}"#)
            }
            if path.hasSuffix("/hydrate") {
                return ok(#"{"messages":[],"hasMore":false,"followUps":[],"modelSelection":null,"contextUsage":null}"#)
            }
            return ok(#"{"items":[],"automations":[],"runs":[],"questions":[]}"#)
        }

        // Launch 1: sign in, switch to secondary session (`web:ws2` / `s2`), and run foreground inbox/workspace refresh.
        let env1 = AppEnvironment(
            keychain: keychain,
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheRoot,
            outboxDirectory: outboxRoot,
            now: { clock.now },
            autoRestore: false,
            enableWebSocket: false,
            enableMessageDiskCache: true,
            registerAsActive: false,
            wireSystemServices: false
        )
        let scene1 = env1.makeSceneSession(isMainWindow: true)
        scene1.updatePhase(.active)

        let baseURL = try #require(URL(string: "https://relaunch.example"))
        let client = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok-live", transport: transport)
        let user = UserPublic(id: "u1", username: "alice", displayName: "Alice", role: "admin")
        let committed = try await env1.commitAuthenticatedSession(
            client: client,
            url: baseURL,
            user: user,
            token: "tok-live"
        )
        #expect(committed)
        let store1 = try #require(env1.currentSession?.store)
        // Simulate legacy stale store selection still pointing at `web:ws1` / `s1`.
        store1.selectedWorkspaceJid = "web:ws1"
        store1.selectedSessionId = "s1"

        await scene1.selectSession(workspaceJid: "web:ws2", sessionId: "s2", switchToChat: true)
        #expect(scene1.selectedWorkspaceJid == "web:ws2")
        #expect(scene1.selectedSessionId == "s2")
        #expect(store1.messagesBySessionKey["web:ws2#agent:s2"]?.map(\.content) == ["S2-initial"])

        // Run foreground `refreshInbox()` -> `refreshWorkspaces()`.
        clock.advance(by: 10)
        let countBeforeForegroundRefresh = recorded.snapshot.count
        await store1.refreshInbox()

        let foregroundRefreshPaths = recorded.snapshot.dropFirst(countBeforeForegroundRefresh).map(\.path)
        #expect(foregroundRefreshPaths.contains("/api/groups"))
        #expect(!foregroundRefreshPaths.contains { $0.contains("/sessions/s1/") })
        #expect(defaults.string(forKey: store1.scopedDefaultsKey(AppStore.lastWorkspaceDefaultsKey)) == "web:ws2")
        #expect(defaults.string(forKey: store1.scopedDefaultsKey(AppStore.lastSessionDefaultsKey)) == "s2")
        #expect(defaults.string(forKey: store1.scopedDefaultsKey(AppStore.lastUserIdDefaultsKey)) == "u1")
        store1.flushPendingMessageCachePersists()
        HCStateCache.flush()

        // Launch 2: force-quit & cold relaunch while an away message arrives on the server.
        includeAwayMessage.setTrue()
        let countBeforeRelaunch = recorded.snapshot.count
        let env2 = AppEnvironment(
            keychain: keychain,
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheRoot,
            outboxDirectory: outboxRoot,
            now: { clock.now },
            autoRestore: false,
            enableWebSocket: false,
            enableMessageDiskCache: true,
            registerAsActive: false,
            wireSystemServices: false
        )
        let (_, restoringSession) = env2.replaceSession(
            reason: .switchAccount,
            state: .restoring,
            serverURL: baseURL.absoluteString,
            username: "alice"
        )
        let scene2 = env2.makeSceneSession(isMainWindow: true)
        let restoreTask = Task { await restoringSession.store.restoreSavedSessionNow() }
        await relaunchMeGate.waitUntilStarted()

        // Frame 1 (while `/api/auth/me` is still in flight and `currentUser == nil`):
        // SWR disk cache provisionally mounts `web:ws2` / `s2` AND hits the user-scoped message disk cache.
        #expect(restoringSession.store.currentUser == nil)
        scene2.seedSelectionSynchronouslyIfPossible()
        #expect(scene2.selectedWorkspaceJid == "web:ws2")
        #expect(scene2.selectedSessionId == "s2")
        #expect(scene2.hasProvisionalCacheSeed)
        await restoringSession.store.messageCacheHydrateTasks["web:ws2#agent:s2"]?.value
        #expect(restoringSession.store.messagesBySessionKey["web:ws2#agent:s2"]?.map(\.content) == ["S2-initial"])
        #expect(restoringSession.store.cachePlaceholderIdsBySessionKey["web:ws2#agent:s2"] == ["m-init"])

        await relaunchMeGate.release()
        await restoreTask.value

        let relaunchPaths = recorded.snapshot.dropFirst(countBeforeRelaunch).map(\.path)
        #expect(scene2.selectedWorkspaceJid == "web:ws2")
        #expect(scene2.selectedSessionId == "s2")
        #expect(!scene2.hasProvisionalCacheSeed)
        #expect(!relaunchPaths.contains { $0.contains("/sessions/s1/") })
        #expect(relaunchPaths.contains { $0.contains("/sessions/s2/hydrate") })
        #expect(restoringSession.store.cachePlaceholderIdsBySessionKey["web:ws2#agent:s2"] == nil)
        #expect(
            restoringSession.store.messagesBySessionKey["web:ws2#agent:s2"]?.map(\.content)
                == ["S2-initial", "S2-away-after-cold-relaunch"]
        )

        // Cancelled `scheduleHydrateCachedMessages` tasks must self-evict so future retries are never wedged.
        let cancelledHydrateTask = restoringSession.store.scheduleHydrateCachedMessages(for: "web:ws1#agent:s1")
        cancelledHydrateTask?.cancel()
        await cancelledHydrateTask?.value
        #expect(restoringSession.store.messageCacheHydrateTasks["web:ws1#agent:s1"] == nil)

        // If the same `(serverURL, username)` is recreated on the server with a new `user.id`,
        // stale disk cache, in-memory messages, AND any in-flight `u1` disk hydration must be fenced out.
        let u1CacheKey = restoringSession.store.sessionMessagesCacheKey(for: "web:ws2#agent:s2")
        let accountCacheDir = try #require(restoringSession.store.stateCacheDirectory)
        HCStateCache.flush()
        #expect(HCStateCache.load(u1CacheKey, as: [ChatMessage].self, in: accountCacheDir) != nil)

        restoringSession.store.messagesBySessionKey.removeValue(forKey: "web:ws2#agent:s2")
        let staleHydrateGate = AsyncGate()
        let inFlightStaleHydrate = Task { @MainActor in
            await restoringSession.store.hydrateCachedMessagesAsync(for: "web:ws2#agent:s2") { _, _ in
                await staleHydrateGate.signalStartedAndWait()
                return [
                    ChatMessage(
                        id: "m-u1-stale",
                        chatJid: "web:ws2#agent:s2",
                        sender: "bot",
                        senderName: "Bot",
                        content: "U1-STALE-LEAK",
                        timestamp: "2026-12-09T00:00:00Z",
                        isFromMe: false
                    ),
                ]
            }
        }
        await staleHydrateGate.waitUntilStarted()

        restoringSession.store.cachePlaceholderIdsBySessionKey["web:ws2#agent:s2"] = ["m-init"]
        let lastUserIdScopedKey = restoringSession.store.scopedDefaultsKey(AppStore.lastUserIdDefaultsKey)
        // Pure property assignment (`store.currentUser = ...`) must NOT trigger destructive cache/outbox resets.
        restoringSession.store.currentUser = UserPublic(id: "u2-pure-preview", username: "alice", displayName: "Alice Preview", role: "admin")
        #expect(restoringSession.store.currentUser?.id == "u2-pure-preview")
        #expect(HCStateCache.load(u1CacheKey, as: [ChatMessage].self, in: accountCacheDir) != nil)
        #expect(restoringSession.store.cachePlaceholderIdsBySessionKey["web:ws2#agent:s2"] == ["m-init"])
        #expect(defaults.string(forKey: lastUserIdScopedKey) == "u1")

        // Authoritative auth reconciliation (`reconcileAuthenticatedAccountUser`) wipes stale `u1` caches
        // and fences out the in-flight `u1` disk hydration task.
        restoringSession.store.reconcileAuthenticatedAccountUser(
            UserPublic(id: "u2", username: "alice", displayName: "Alice 2", role: "admin")
        )
        await staleHydrateGate.release()
        await inFlightStaleHydrate.value

        HCStateCache.flush()
        #expect(HCStateCache.load(u1CacheKey, as: [ChatMessage].self, in: accountCacheDir) == nil)
        #expect(restoringSession.store.messagesBySessionKey.isEmpty)
        #expect(restoringSession.store.cachePlaceholderIdsBySessionKey.isEmpty)
        #expect(defaults.string(forKey: lastUserIdScopedKey) == "u2")

        // Signing out clears the persisted `lastUserIdDefaultsKey` alongside workspace/session defaults,
        // and signed-out / ephemeral stores never persist `lastUserIdDefaultsKey`.
        await restoringSession.store.signOut()
        #expect(defaults.string(forKey: lastUserIdScopedKey) == nil)
        restoringSession.store.currentUser = UserPublic(id: "u-signed-out", username: "ghost", displayName: "Ghost", role: "member")
        restoringSession.store.reconcileAuthenticatedAccountUser(
            UserPublic(id: "u-signed-out", username: "ghost", displayName: "Ghost", role: "member")
        )
        #expect(defaults.string(forKey: restoringSession.store.scopedDefaultsKey(AppStore.lastUserIdDefaultsKey)) == nil)
        let demoSession = env2.enterDemoSession()
        demoSession.store.reconcileAuthenticatedAccountUser(
            UserPublic(id: "u-demo", username: "demo", displayName: "Demo", role: "member")
        )
        #expect(defaults.string(forKey: demoSession.store.scopedDefaultsKey(AppStore.lastUserIdDefaultsKey)) == nil)
    }

    @Test("Multi-window non-bundled workspace refresh preserves sibling selections and clears composer state when a window's last session disappears")
    func multiWindowWorkspaceRefreshPreservesSiblingSelectionAndClearsEmptySessionComposerState() async throws {
        let ws2Empty = LockedFlag()
        let transport = ClosureHTTPTransport { request in
            let path = request.url?.path ?? ""
            let ok = { (json: String) in
                (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            if path == "/api/groups" {
                return ok("""
                {
                  "groups": {
                    "web:ws1": {"name": "WS1", "folder": "ws1", "is_my_home": true},
                    "web:ws2": {"name": "WS2", "folder": "ws2", "is_my_home": false}
                  }
                }
                """)
            }
            if path.hasPrefix("/api/groups/"), path.hasSuffix("/agents") {
                let rawJid = String(path.dropFirst("/api/groups/".count).dropLast("/agents".count))
                let jid = rawJid.removingPercentEncoding ?? rawJid
                if jid == "web:ws1" {
                    return ok(#"{"agents":[{"id":"s1","name":"Primary","status":"idle","created_at":"2026-12-09T00:00:00Z"}],"hasMore":false}"#)
                }
                if jid == "web:ws2" {
                    if ws2Empty.value {
                        return ok(#"{"agents":[],"hasMore":false}"#)
                    }
                    return ok(#"{"agents":[{"id":"s2","name":"Secondary","status":"idle","created_at":"2026-12-09T00:01:00Z"}],"hasMore":false}"#)
                }
            }
            if path.hasSuffix("/hydrate") {
                return ok(#"{"messages":[],"hasMore":false,"followUps":[],"modelSelection":null,"contextUsage":null}"#)
            }
            return ok(#"{"items":[]}"#)
        }

        let (env, defaults, suite) = try makeEnvironment(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }

        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://multi-refresh.example",
            username: "alice"
        )
        let store = session.store
        store.activateIdentity(serverURL: "https://multi-refresh.example", username: "alice")
        store.apiClient = store.makeAPIClient(baseURL: URL(string: "https://multi-refresh.example")!, sessionToken: "tok")
        store.currentUser = UserPublic(id: "u1", username: "alice", displayName: "Alice", role: "admin")
        store.connectionState = .connected(demo: false)
        store.workspaces = [
            WorkspaceGroup(jid: "web:ws1", name: "WS1", folder: "ws1", isMyHome: true),
            WorkspaceGroup(jid: "web:ws2", name: "WS2", folder: "ws2"),
        ]
        store.sessionsByWorkspace["web:ws1"] = [
            SessionInfo(id: "s1", name: "Primary", status: "idle", createdAt: "2026-12-09T00:00:00Z"),
        ]
        store.sessionsByWorkspace["web:ws2"] = [
            SessionInfo(id: "s2", name: "Secondary", status: "idle", createdAt: "2026-12-09T00:01:00Z"),
        ]

        let mainScene = env.makeSceneSession(isMainWindow: true)
        let auxScene = env.makeSceneSession(isMainWindow: false)
        await auxScene.selectSession(workspaceJid: "web:ws2", sessionId: "s2", switchToChat: true)
        auxScene.composerText = "draft in s2"
        // Select mainScene last so UserDefaults tracks `web:ws1` / `s1` as most-recently-active.
        await mainScene.selectSession(workspaceJid: "web:ws1", sessionId: "s1", switchToChat: true)

        // Step A + Step B non-bundled refresh must preserve both windows independently.
        await store.refreshWorkspaces()
        #expect(store.chatError == nil)
        #expect(mainScene.selectedWorkspaceJid == "web:ws1")
        #expect(mainScene.selectedSessionId == "s1")
        #expect(auxScene.selectedWorkspaceJid == "web:ws2")
        #expect(auxScene.selectedSessionId == "s2")
        #expect(auxScene.composerText == "draft in s2")
        #expect(defaults.string(forKey: store.scopedDefaultsKey(AppStore.lastWorkspaceDefaultsKey)) == "web:ws1")
        #expect(defaults.string(forKey: store.scopedDefaultsKey(AppStore.lastSessionDefaultsKey)) == "s1")

        // When `s2` is deleted and `web:ws2` now has 0 sessions, `auxScene` clears its session & composer
        // state without overwriting `mainScene`'s UserDefaults selection.
        ws2Empty.setTrue()
        await store.refreshWorkspaces()
        #expect(store.chatError == nil)
        #expect(mainScene.selectedWorkspaceJid == "web:ws1")
        #expect(mainScene.selectedSessionId == "s1")
        #expect(auxScene.selectedWorkspaceJid == "web:ws2")
        #expect(auxScene.selectedSessionId == nil)
        #expect(auxScene.composerText.isEmpty)
        #expect(defaults.string(forKey: store.scopedDefaultsKey(AppStore.lastWorkspaceDefaultsKey)) == "web:ws1")
        #expect(defaults.string(forKey: store.scopedDefaultsKey(AppStore.lastSessionDefaultsKey)) == "s1")
    }

    struct SeedDecisionCase: Sendable, CustomTestStringConvertible {
        let label: String
        let inputs: SceneSession.SeedSelectionInputs
        let expected: SceneSession.SeedSelectionDecision

        var testDescription: String { label }

        static func baseInputs() -> SceneSession.SeedSelectionInputs {
            SceneSession.SeedSelectionInputs(
                isConnected: true,
                workspaceJids: ["web:ws1", "web:ws2"],
                sessionIdsByWorkspace: [
                    "web:ws1": ["s1-first", "s-shared"],
                    "web:ws2": ["s2-first", "s-shared"],
                ],
                hasBlockingPendingSystemRoute: false,
                needsLiveBootstrapAfterCacheHydration: false,
                hasAuthenticatedUser: true,
                isLoadingSessions: false,
                hasPendingLiveBootstrapTask: false,
                storeSelectedWorkspaceJid: nil,
                storeSelectedSessionId: nil,
                pendingOpenChatDetail: false,
                populatedMessageSessionKeys: [],
                nonEmptyPlaceholderSessionKeys: [],
                persistsSessionState: true,
                savedWorkspaceJid: nil,
                savedSessionId: nil,
                sceneSelectedWorkspaceJid: nil,
                sceneSelectedSessionId: nil,
                sceneExpandedWorkspaces: [],
                hasProvisionalCacheSeed: false,
                hasActiveNewSessionSheet: false,
                hasComposerDraftText: false,
                hasComposerAttachments: false,
                selectedTab: .chat,
                chatInboxPresented: false
            )
        }

        static let allCases: [SeedDecisionCase] = [
            {
                var i = baseInputs()
                i.isConnected = false
                return SeedDecisionCase(label: "disconnected returns noOp", inputs: i, expected: .noOp)
            }(),
            {
                var i = baseInputs()
                i.hasBlockingPendingSystemRoute = true
                return SeedDecisionCase(label: "blocking pending system route returns noOp", inputs: i, expected: .noOp)
            }(),
            {
                var i = baseInputs()
                i.sceneSelectedWorkspaceJid = "web:ws1"
                i.sceneSelectedSessionId = "s1-first"
                return SeedDecisionCase(label: "already selected live session returns noOp", inputs: i, expected: .noOp)
            }(),
            {
                var i = baseInputs()
                i.sceneSelectedWorkspaceJid = "web:ws1"
                i.sceneSelectedSessionId = nil
                i.hasComposerDraftText = true
                return SeedDecisionCase(label: "zero-session workspace with composer draft blocks auto-upgrade", inputs: i, expected: .noOp)
            }(),
            {
                var i = baseInputs()
                i.sceneSelectedWorkspaceJid = "web:ws2"
                i.sceneSelectedSessionId = nil
                return SeedDecisionCase(
                    label: "zero-session workspace without draft upgrades to first session",
                    inputs: i,
                    expected: .selectSession(
                        workspaceJid: "web:ws2",
                        sessionId: "s2-first",
                        key: "web:ws2#agent:s2-first",
                        switchToChat: false,
                        persistDefaults: true,
                        isProvisional: false,
                        loadContent: true
                    )
                )
            }(),
            {
                var i = baseInputs()
                i.savedWorkspaceJid = nil
                i.savedSessionId = "s-shared"
                return SeedDecisionCase(
                    label: "orphaned savedSessionId without savedWorkspaceJid never attaches to unrelated workspace",
                    inputs: i,
                    expected: .selectSession(
                        workspaceJid: "web:ws1",
                        sessionId: "s1-first",
                        key: "web:ws1#agent:s1-first",
                        switchToChat: false,
                        persistDefaults: true,
                        isProvisional: false,
                        loadContent: true
                    )
                )
            }(),
            {
                var i = baseInputs()
                i.needsLiveBootstrapAfterCacheHydration = true
                i.hasAuthenticatedUser = false
                i.savedWorkspaceJid = "web:ws2"
                i.savedSessionId = "s-shared"
                return SeedDecisionCase(
                    label: "cold-start SWR cache seed marks provisional without persisting defaults or live-loading",
                    inputs: i,
                    expected: .selectSession(
                        workspaceJid: "web:ws2",
                        sessionId: "s-shared",
                        key: "web:ws2#agent:s-shared",
                        switchToChat: false,
                        persistDefaults: false,
                        isProvisional: true,
                        loadContent: false
                    )
                )
            }(),
            {
                var i = baseInputs()
                i.hasProvisionalCacheSeed = true
                i.savedWorkspaceJid = "web:ws2"
                i.savedSessionId = "s2-first"
                i.sceneSelectedWorkspaceJid = "web:ws2"
                i.sceneSelectedSessionId = "s2-first"
                i.populatedMessageSessionKeys = ["web:ws2#agent:s2-first"]
                i.nonEmptyPlaceholderSessionKeys = ["web:ws2#agent:s2-first"]
                return SeedDecisionCase(
                    label: "provisional reconcile matching active session finalizes and reloads placeholder messages",
                    inputs: i,
                    expected: .finalizeMatchingProvisionalSeed(
                        workspaceJid: "web:ws2",
                        sessionId: "s2-first",
                        key: "web:ws2#agent:s2-first",
                        persistDefaults: true,
                        loadContent: true
                    )
                )
            }(),
            {
                var i = baseInputs()
                i.hasProvisionalCacheSeed = true
                i.savedWorkspaceJid = "web:ws2"
                i.savedSessionId = "s2-first"
                i.sceneSelectedWorkspaceJid = "web:ws1"
                i.sceneSelectedSessionId = "s1-first"
                i.selectedTab = .chat
                i.chatInboxPresented = false
                return SeedDecisionCase(
                    label: "provisional reconcile diverging to backfilled saved session switches chat detail",
                    inputs: i,
                    expected: .selectSession(
                        workspaceJid: "web:ws2",
                        sessionId: "s2-first",
                        key: "web:ws2#agent:s2-first",
                        switchToChat: true,
                        persistDefaults: true,
                        isProvisional: false,
                        loadContent: true
                    )
                )
            }(),
            {
                var i = baseInputs()
                i.sessionIdsByWorkspace = ["web:ws1": [], "web:ws2": []]
                return SeedDecisionCase(
                    label: "empty workspace seeds workspace expansion and persists nil session default",
                    inputs: i,
                    expected: .seedEmptyWorkspace(
                        workspaceJid: "web:ws1",
                        isProvisional: false,
                        persistDefaults: true
                    )
                )
            }(),
        ]
    }

    @Test(
        "Pure seed selection decision table covers provisional cache, orphaned savedSessionId, and zero-session upgrade branches",
        arguments: SeedDecisionCase.allCases
    )
    func seedSelectionDecisionTableCoversAllBranchesAndOrphanedSavedSession(_ testCase: SeedDecisionCase) {
        let actual = SceneSession.resolveSeedSelection(testCase.inputs)
        #expect(actual == testCase.expected)

        let cachePreset = SceneSession.SeedSelectionInputs.cacheHydration(
            workspaces: [WorkspaceGroup(jid: "web:ws1", name: "WS1", folder: "ws1")],
            sessionsByWorkspace: ["web:ws1": [SessionInfo(id: "s1", name: "S1", createdAt: "2026-12-09T00:00:00Z")]],
            savedWorkspaceJid: "web:ws1",
            savedSessionId: "s1",
            persistsSessionState: true
        )
        #expect(cachePreset.needsLiveBootstrapAfterCacheHydration)
        #expect(!cachePreset.hasAuthenticatedUser)
        #expect(cachePreset.hasPendingLiveBootstrapTask)
        #expect(cachePreset.sessionIdsByWorkspace["web:ws1"] == ["s1"])
    }

    @Test("Repeated synchronous seed calls are idempotent and mid-refresh user session switch is never overwritten")
    func repeatedSynchronousSeedCallsAreIdempotentAndMidRefreshUserSwitchWins() async throws {
        let ws1AgentsGate = AsyncGate()
        let hydratedPaths = LockedCapturedRequests()
        let transport = ClosureHTTPTransport { request in
            let path = request.url?.path ?? ""
            let ok = { (json: String) in
                (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            if path == "/api/groups" {
                return ok("""
                {
                  "groups": {
                    "web:ws1": {"name": "WS1", "folder": "ws1", "is_my_home": true},
                    "web:ws2": {"name": "WS2", "folder": "ws2", "is_my_home": false}
                  }
                }
                """)
            }
            if path.hasPrefix("/api/groups/"), path.hasSuffix("/agents") {
                let rawJid = String(path.dropFirst("/api/groups/".count).dropLast("/agents".count))
                let jid = rawJid.removingPercentEncoding ?? rawJid
                if jid == "web:ws1" {
                    await ws1AgentsGate.signalStartedAndWait()
                    return ok(#"{"agents":[{"id":"s1","name":"Primary","status":"idle","created_at":"2026-12-09T00:00:00Z"},{"id":"s1-alt","name":"Alt","status":"idle","created_at":"2026-12-09T00:01:00Z"}],"hasMore":false}"#)
                }
                if jid == "web:ws2" {
                    return ok(#"{"agents":[{"id":"s2","name":"Secondary","status":"idle","created_at":"2026-12-09T00:02:00Z"}],"hasMore":false}"#)
                }
            }
            if path.hasSuffix("/hydrate") {
                hydratedPaths.record(method: "GET", path: path, body: "")
                return ok(#"{"messages":[{"id":"m1","chat_jid":"web:ws1#agent:s1-alt","sender":"bot","sender_name":"Bot","content":"ok","timestamp":"2026-12-09T00:00:00Z","is_from_me":false}],"hasMore":false,"followUps":[],"modelSelection":null,"contextUsage":null}"#)
            }
            return ok(#"{"items":[]}"#)
        }

        let (env, defaults, suite) = try makeEnvironment(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }

        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://idempotent-seed.example",
            username: "alice"
        )
        let store = session.store
        store.activateIdentity(serverURL: "https://idempotent-seed.example", username: "alice")
        store.apiClient = store.makeAPIClient(baseURL: URL(string: "https://idempotent-seed.example")!, sessionToken: "tok")
        store.currentUser = UserPublic(id: "u1", username: "alice", displayName: "Alice", role: "admin")
        store.connectionState = .connected(demo: false)
        store.workspaces = [
            WorkspaceGroup(jid: "web:ws1", name: "WS1", folder: "ws1", isMyHome: true),
            WorkspaceGroup(jid: "web:ws2", name: "WS2", folder: "ws2"),
        ]
        store.sessionsByWorkspace["web:ws1"] = [
            SessionInfo(id: "s1", name: "Primary", status: "idle", createdAt: "2026-12-09T00:00:00Z"),
            SessionInfo(id: "s1-alt", name: "Alt", status: "idle", createdAt: "2026-12-09T00:01:00Z"),
        ]
        store.sessionsByWorkspace["web:ws2"] = [
            SessionInfo(id: "s2", name: "Secondary", status: "idle", createdAt: "2026-12-09T00:02:00Z"),
        ]
        store.messagesBySessionKey["web:ws1#agent:s1"] = [
            ChatMessage(
                id: "m-initial-s1",
                chatJid: "web:ws1#agent:s1",
                sender: "bot",
                senderName: "Bot",
                content: "Initial S1",
                timestamp: "2026-12-09T00:00:00Z",
                isFromMe: false
            ),
        ]

        let scene = env.makeSceneSession(isMainWindow: true)
        scene.seedSelectionSynchronouslyIfPossible()
        let firstTrigger = scene.openChatDetailTrigger
        #expect(scene.selectedWorkspaceJid == "web:ws1")
        #expect(scene.selectedSessionId == "s1")

        for _ in 0..<4 {
            scene.seedSelectionSynchronouslyIfPossible()
        }
        #expect(scene.selectedWorkspaceJid == "web:ws1")
        #expect(scene.selectedSessionId == "s1")
        #expect(scene.openChatDetailTrigger == firstTrigger)

        // Start a workspace refresh and switch the user's active session mid-refresh before Step A reconciliation runs.
        let refreshTask = Task { await store.refreshWorkspaces() }
        await ws1AgentsGate.waitUntilStarted()
        scene.beginSelectingSession(workspaceJid: "web:ws1", sessionId: "s1-alt")
        await ws1AgentsGate.release()
        await refreshTask.value

        #expect(scene.selectedWorkspaceJid == "web:ws1")
        #expect(scene.selectedSessionId == "s1-alt")
        #expect(defaults.string(forKey: store.scopedDefaultsKey(AppStore.lastSessionDefaultsKey)) == "s1-alt")
        let loadedPaths = hydratedPaths.snapshot.map(\.path)
        #expect(loadedPaths.contains { $0.contains("/sessions/s1-alt/hydrate") })
        #expect(!loadedPaths.contains { $0.contains("/sessions/s1/hydrate") })
    }

    #if DEBUG
    @Test("Server user.id recreation wipes previous user's SQLite data and atomically migrates in-flight new-user writes onto the reopened disk LocalStore")
    func userIdRecreationResetMigratesInFlightOutboxWritesToReopenedDiskLocalStore() async throws {
        let suite = "io.happyclaw.tests.userid-cutover.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let localRoot = tempRoot.appendingPathComponent("localstore", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempRoot)
        }

        let env = AppEnvironment(
            keychain: SessionTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: tempRoot.appendingPathComponent("cache", isDirectory: true),
            localStoreRootDirectory: localRoot,
            outboxDirectory: tempRoot.appendingPathComponent("outbox", isDirectory: true),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )

        let server = "https://userid-cutover.example"
        let account = try AccountIdentityKey(serverURL: server, userId: "alice")
        let initialDiskStore = try LocalStore.open(account: account, rootDirectory: localRoot)
        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: server,
            username: "alice",
            localStore: initialDiskStore
        )
        let store = session.store
        store.activateIdentity(serverURL: server, username: "alice")
        store.reconcileAuthenticatedAccountUser(
            UserPublic(id: "u1", username: "alice", displayName: "Alice 1", role: "admin")
        )
        await store.ownership.verification?.value

        try await session.activeEventRouter.commitOutboxUpsert(
            LocalOutboxEntry(
                clientMessageId: "u1-stale-outbox",
                sessionKey: "web:ws1#agent:s1-u1",
                content: "unsent from deleted u1",
                timestamp: "2026-12-09T00:00:00Z"
            )
        )
        try await session.activeEventRouter.commitWorkspacesAndSessions(
            workspaces: [WorkspaceGroup(jid: "web:ws1", name: "WS1-U1", folder: "ws1", isMyHome: true)],
            sessions: [
                LocalSessionRow(
                    workspaceJid: "web:ws1",
                    session: SessionInfo(id: "s1-u1", name: "U1 Session", status: "idle", createdAt: "2026-12-09T00:00:00Z")
                ),
            ],
            replacedWorkspaceJids: ["web:ws1"]
        )
        try await session.activeEventRouter.commitMessagesPage(
            sessionKey: "web:ws1#agent:s1-u1",
            messages: [
                ChatMessage(
                    id: "m-u1",
                    chatJid: "web:ws1#agent:s1-u1",
                    sender: "bot",
                    senderName: "Bot",
                    content: "U1 message",
                    timestamp: "2026-12-09T00:00:01Z",
                    isFromMe: false,
                    ingestSequence: 1
                ),
            ]
        )
        session.activeEventRouter.enqueueReadAnchorCommit("m-u1", for: "web:ws1#agent:s1-u1")
        await session.activeEventRouter.drainPendingWrites()
        #expect(try await session.localStoreReader?.pendingOutboxCount() == 1)

        // Pure property assignment must never trigger a LocalStore wipe.
        store.currentUser = UserPublic(id: "u2-pure", username: "alice", displayName: "Alice Pure", role: "admin")
        #expect(session.localStore?.databaseURL != nil)
        #expect(try await session.localStoreReader?.pendingOutboxCount() == 1)

        let reopenGate = AsyncGate()
        session.userChangeLocalStoreResetBeforeReopenHook = {
            await reopenGate.signalStartedAndWait()
        }

        store.reconcileAuthenticatedAccountUser(
            UserPublic(id: "u2", username: "alice", displayName: "Alice 2", role: "admin")
        )
        // Temporary in-memory LocalStore is bound synchronously so new writes during disk wipe are never lost.
        #expect(session.localStore?.databaseURL == nil)

        await reopenGate.waitUntilStarted()
        session.activeEventRouter.enqueueOutboxUpsert(
            LocalOutboxEntry(
                clientMessageId: "u2-inflight-outbox",
                sessionKey: "web:ws2#agent:s2-u2",
                content: "authored by u2 while disk reset is in flight",
                timestamp: "2026-12-09T01:00:00Z"
            )
        )
        session.activeEventRouter.enqueueWorkspacesAndSessionsCommit(
            workspaces: [WorkspaceGroup(jid: "web:ws2", name: "WS2-U2", folder: "ws2", isMyHome: true)],
            sessions: [
                LocalSessionRow(
                    workspaceJid: "web:ws2",
                    session: SessionInfo(id: "s2-u2", name: "U2 Session", status: "idle", createdAt: "2026-12-09T01:00:00Z")
                ),
            ],
            replacedWorkspaceJids: ["web:ws2"]
        )
        session.activeEventRouter.enqueueMessagesPageCommit(
            sessionKey: "web:ws2#agent:s2-u2",
            messages: [
                ChatMessage(
                    id: "m-u2-10",
                    chatJid: "web:ws2#agent:s2-u2",
                    sender: "alice",
                    senderName: "Alice 2",
                    content: "Hello from u2",
                    timestamp: "2026-12-09T01:00:01Z",
                    isFromMe: true,
                    ingestSequence: 10
                ),
                ChatMessage(
                    id: "m-u2-11",
                    chatJid: "web:ws2#agent:s2-u2",
                    sender: "bot",
                    senderName: "Bot",
                    content: "Reply to u2",
                    timestamp: "2026-12-09T01:00:02Z",
                    isFromMe: false,
                    ingestSequence: 11
                ),
            ]
        )
        session.activeEventRouter.enqueueReadAnchorCommit("m-u2-11", for: "web:ws2#agent:s2-u2")
        session.activeEventRouter.enqueueLastSelectedSessionKeyCommit("web:ws2#agent:s2-u2")

        await reopenGate.release()
        await session.userChangeLocalStoreResetTask?.value
        await session.activeEventRouter.drainPendingWrites()

        #expect(session.localStore?.databaseURL != nil)
        let reader = try #require(session.localStoreReader)
        #expect(try await reader.fetchOutbox().map(\.clientMessageId) == ["u2-inflight-outbox"])
        #expect(try await reader.fetchWorkspaces().map(\.jid) == ["web:ws2"])
        #expect(try await reader.fetchSessions(workspaceJid: "web:ws1").isEmpty)
        #expect(try await reader.fetchSessions(workspaceJid: "web:ws2").map(\.session.id) == ["s2-u2"])
        #expect(try await reader.fetchMessages(sessionKey: "web:ws1#agent:s1-u1").isEmpty)
        #expect(try await reader.fetchMessages(sessionKey: "web:ws2#agent:s2-u2").map(\.id) == ["m-u2-10", "m-u2-11"])
        #expect(try await reader.fetchCoverage(sessionKey: "web:ws2#agent:s2-u2") == [try LocalCoverageInterval(fromSeq: 10, toSeq: 11)])
        #expect(try await reader.fetchReadAnchor(sessionKey: "web:ws1#agent:s1-u1") == nil)
        #expect(try await reader.fetchReadAnchor(sessionKey: "web:ws2#agent:s2-u2")?.messageId == "m-u2-11")
        #expect(try await reader.fetchSyncState().lastSelectedSessionKey == "web:ws2#agent:s2-u2")

        await session.close(reason: .switchAccount)
        let reopenedCold = try LocalStore.open(account: account, rootDirectory: localRoot)
        defer { try? reopenedCold.close() }
        #expect(try await reopenedCold.reader.fetchOutbox().map(\.clientMessageId) == ["u2-inflight-outbox"])
        #expect(try await reopenedCold.reader.fetchMessages(sessionKey: "web:ws2#agent:s2-u2").map(\.id) == ["m-u2-10", "m-u2-11"])
    }

    @Test("Back-to-back user.id recreation resets serialize disk teardown, fence superseded epochs, and settle on the latest user's on-disk LocalStore")
    func consecutiveUserIdRecreationResetsSettleOnLatestEpochWithoutClobber() async throws {
        let suite = "io.happyclaw.tests.userid-chained.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let localRoot = tempRoot.appendingPathComponent("localstore", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempRoot)
        }

        let env = AppEnvironment(
            keychain: SessionTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: tempRoot.appendingPathComponent("cache", isDirectory: true),
            localStoreRootDirectory: localRoot,
            outboxDirectory: tempRoot.appendingPathComponent("outbox", isDirectory: true),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )

        let server = "https://userid-chained.example"
        let account = try AccountIdentityKey(serverURL: server, userId: "alice")
        let initialDiskStore = try LocalStore.open(account: account, rootDirectory: localRoot)
        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: server,
            username: "alice",
            localStore: initialDiskStore
        )
        let store = session.store
        store.activateIdentity(serverURL: server, username: "alice")
        store.reconcileAuthenticatedAccountUser(
            UserPublic(id: "u1", username: "alice", displayName: "Alice 1", role: "admin")
        )
        try await session.activeEventRouter.commitOutboxUpsert(
            LocalOutboxEntry(
                clientMessageId: "u1-outbox",
                sessionKey: "web:ws1#agent:s1",
                content: "u1",
                timestamp: "2026-12-09T00:00:00Z"
            )
        )

        let firstResetGate = FirstInvocationGate()
        session.userChangeLocalStoreResetBeforeReopenHook = {
            await firstResetGate.interceptIfFirstInvocation()
        }

        // Reset #1: u1 -> u2 pauses right after wiping u1's disk store and before reopening disk.
        store.reconcileAuthenticatedAccountUser(
            UserPublic(id: "u2", username: "alice", displayName: "Alice 2", role: "admin")
        )
        await firstResetGate.waitUntilFirstInvocationEntered()
        session.activeEventRouter.enqueueOutboxUpsert(
            LocalOutboxEntry(
                clientMessageId: "u2-superseded-outbox",
                sessionKey: "web:ws1#agent:s2",
                content: "u2 superseded",
                timestamp: "2026-12-09T01:00:00Z"
            )
        )

        // Reset #2: u2 -> u3 fires while Reset #1 is still suspended (so oldStore is u2's in-memory store).
        store.reconcileAuthenticatedAccountUser(
            UserPublic(id: "u3", username: "alice", displayName: "Alice 3", role: "admin")
        )
        session.activeEventRouter.enqueueOutboxUpsert(
            LocalOutboxEntry(
                clientMessageId: "u3-winning-outbox",
                sessionKey: "web:ws1#agent:s3",
                content: "u3 authoritative",
                timestamp: "2026-12-09T02:00:00Z"
            )
        )

        await firstResetGate.releaseFirstInvocation()
        await session.userChangeLocalStoreResetTask?.value
        await session.activeEventRouter.drainPendingWrites()

        #expect(session.localStore?.databaseURL != nil)
        #expect(defaults.string(forKey: store.scopedDefaultsKey(AppStore.lastUserIdDefaultsKey)) == "u3")
        let reader = try #require(session.localStoreReader)
        #expect(try await reader.fetchOutbox().map(\.clientMessageId) == ["u3-winning-outbox"])

        await session.close(reason: .switchAccount)
    }
    #endif

    @Test("Unbundled multi-workspace refresh deduplicates Step A and Step B content loads so each visible session hydrates at most once")
    func unbundledMultiWorkspaceRefreshHydratesSelectedSessionAtMostOnce() async throws {
        let hydrateCounter = LockedRequestCounter()
        let transport = ClosureHTTPTransport { request in
            let path = request.url?.path ?? ""
            let ok = { (json: String) in
                (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            if path == "/api/groups" {
                return ok("""
                {
                  "groups": {
                    "web:ws1": {"name": "WS1", "folder": "ws1", "is_my_home": true},
                    "web:ws2": {"name": "WS2", "folder": "ws2", "is_my_home": false}
                  }
                }
                """)
            }
            if path.hasPrefix("/api/groups/"), path.hasSuffix("/agents") {
                let rawJid = String(path.dropFirst("/api/groups/".count).dropLast("/agents".count))
                let jid = rawJid.removingPercentEncoding ?? rawJid
                if jid == "web:ws1" {
                    return ok(#"{"agents":[{"id":"s1","name":"Primary","status":"idle","created_at":"2026-12-09T00:00:00Z"}],"hasMore":false}"#)
                }
                if jid == "web:ws2" {
                    return ok(#"{"agents":[{"id":"s2","name":"Secondary","status":"idle","created_at":"2026-12-09T00:01:00Z"}],"hasMore":false}"#)
                }
            }
            if path.hasSuffix("/hydrate") {
                hydrateCounter.record(path)
                return ok(#"{"messages":[{"id":"m1","role":"assistant","content":"ok","created_at":"2026-12-09T00:00:00Z"}],"hasMore":false,"followUps":[],"modelSelection":null,"contextUsage":null}"#)
            }
            return ok(#"{"items":[]}"#)
        }

        let (env, defaults, suite) = try makeEnvironment(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }

        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://dedup-refresh.example",
            username: "alice"
        )
        let store = session.store
        store.activateIdentity(serverURL: "https://dedup-refresh.example", username: "alice")
        store.apiClient = store.makeAPIClient(baseURL: URL(string: "https://dedup-refresh.example")!, sessionToken: "tok")
        store.reconcileAuthenticatedAccountUser(
            UserPublic(id: "u1", username: "alice", displayName: "Alice", role: "admin")
        )
        store.connectionState = .connected(demo: false)
        store.workspaces = [
            WorkspaceGroup(jid: "web:ws1", name: "WS1", folder: "ws1", isMyHome: true),
            WorkspaceGroup(jid: "web:ws2", name: "WS2", folder: "ws2"),
        ]
        store.sessionsByWorkspace["web:ws1"] = [
            SessionInfo(id: "s1", name: "Primary", status: "idle", createdAt: "2026-12-09T00:00:00Z"),
        ]
        store.sessionsByWorkspace["web:ws2"] = [
            SessionInfo(id: "s2", name: "Secondary", status: "idle", createdAt: "2026-12-09T00:01:00Z"),
        ]

        let mainScene = env.makeSceneSession(isMainWindow: true)
        let auxScene = env.makeSceneSession(isMainWindow: false)
        await auxScene.selectSession(workspaceJid: "web:ws2", sessionId: "s2", switchToChat: true, loadContent: false)
        await mainScene.selectSession(workspaceJid: "web:ws1", sessionId: "s1", switchToChat: true, loadContent: false)
        store.messagesBySessionKey.removeAll()

        await store.refreshWorkspaces()

        let paths = hydrateCounter.allPaths
        #expect(paths.filter { $0.contains("/sessions/s1/hydrate") }.count == 1)
        #expect(paths.filter { $0.contains("/sessions/s2/hydrate") }.count == 1)
    }

    @Test("Deleting a session reconciles only matching windows, clears composer and persisted session default when the last session is removed, and leaves sibling windows untouched")
    func multiWindowDeleteSessionReconcilesAffectedWindowWithoutDisturbingSibling() async throws {
        let ws1RemainingIds = LockedBox<[String]>(["s1", "s1-next"])
        let transport = ClosureHTTPTransport { request in
            let method = request.httpMethod ?? "GET"
            let path = request.url?.path ?? ""
            let ok = { (json: String) in
                (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            if method == "DELETE", path.hasPrefix("/api/groups/") {
                if let range = path.range(of: "/sessions/") {
                    let deletedId = String(path[range.upperBound...]).removingPercentEncoding ?? String(path[range.upperBound...])
                    ws1RemainingIds.withLock { $0.removeAll { $0 == deletedId } }
                }
                return ok("{}")
            }
            if path.hasPrefix("/api/groups/"), path.hasSuffix("/agents") {
                let rawJid = String(path.dropFirst("/api/groups/".count).dropLast("/agents".count))
                let jid = rawJid.removingPercentEncoding ?? rawJid
                if jid == "web:ws1" {
                    let remaining = ws1RemainingIds.withLock { $0 }
                    let entries = remaining.map { id in
                        #"{"id":"\#(id)","name":"\#(id)","status":"idle","created_at":"2026-12-09T00:00:00Z"}"#
                    }.joined(separator: ",")
                    return ok(#"{"agents":[\#(entries)],"hasMore":false}"#)
                }
                if jid == "web:ws2" {
                    return ok(#"{"agents":[{"id":"s2","name":"Secondary","status":"idle","created_at":"2026-12-09T00:01:00Z"}],"hasMore":false}"#)
                }
            }
            if path.hasSuffix("/hydrate") {
                return ok(#"{"messages":[],"hasMore":false,"followUps":[],"modelSelection":null,"contextUsage":null}"#)
            }
            return ok(#"{"items":[]}"#)
        }

        let (env, defaults, suite) = try makeEnvironment(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }

        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://multi-delete.example",
            username: "alice"
        )
        let store = session.store
        store.activateIdentity(serverURL: "https://multi-delete.example", username: "alice")
        store.apiClient = store.makeAPIClient(baseURL: URL(string: "https://multi-delete.example")!, sessionToken: "tok")
        store.reconcileAuthenticatedAccountUser(
            UserPublic(id: "u1", username: "alice", displayName: "Alice", role: "admin")
        )
        store.connectionState = .connected(demo: false)
        store.workspaces = [
            WorkspaceGroup(jid: "web:ws1", name: "WS1", folder: "ws1", isMyHome: true),
            WorkspaceGroup(jid: "web:ws2", name: "WS2", folder: "ws2"),
        ]
        store.sessionsByWorkspace["web:ws1"] = [
            SessionInfo(id: "s1", name: "s1", status: "idle", createdAt: "2026-12-09T00:00:00Z"),
            SessionInfo(id: "s1-next", name: "s1-next", status: "idle", createdAt: "2026-12-09T00:00:00Z"),
        ]
        store.sessionsByWorkspace["web:ws2"] = [
            SessionInfo(id: "s2", name: "Secondary", status: "idle", createdAt: "2026-12-09T00:01:00Z"),
        ]

        let mainScene = env.makeSceneSession(isMainWindow: true)
        let auxScene = env.makeSceneSession(isMainWindow: false)
        await auxScene.selectSession(workspaceJid: "web:ws2", sessionId: "s2", switchToChat: true)
        auxScene.composerText = "sibling-draft"
        auxScene.composerFollowUpMode = .steer
        // Select mainScene last so UserDefaults tracks `web:ws1` / `s1`.
        await mainScene.selectSession(workspaceJid: "web:ws1", sessionId: "s1", switchToChat: true)

        await store.deleteSession(workspaceJid: "web:ws1", sessionId: "s1")
        #expect(mainScene.selectedWorkspaceJid == "web:ws1")
        #expect(mainScene.selectedSessionId == "s1-next")
        #expect(defaults.string(forKey: store.scopedDefaultsKey(AppStore.lastWorkspaceDefaultsKey)) == "web:ws1")
        #expect(defaults.string(forKey: store.scopedDefaultsKey(AppStore.lastSessionDefaultsKey)) == "s1-next")
        #expect(auxScene.selectedWorkspaceJid == "web:ws2")
        #expect(auxScene.selectedSessionId == "s2")
        #expect(auxScene.composerText == "sibling-draft")
        #expect(auxScene.composerFollowUpMode == .steer)

        // Deleting the last remaining session in `web:ws1` clears `mainScene` composer state & persisted session default
        // without disturbing `auxScene` on `web:ws2`.
        mainScene.composerText = "transient-last-session-draft"
        mainScene.composerFollowUpMode = .steer
        await store.deleteSession(workspaceJid: "web:ws1", sessionId: "s1-next")
        #expect(mainScene.selectedWorkspaceJid == "web:ws1")
        #expect(mainScene.selectedSessionId == nil)
        #expect(mainScene.composerText.isEmpty)
        #expect(mainScene.composerFollowUpMode == .queue)
        #expect(defaults.string(forKey: store.scopedDefaultsKey(AppStore.lastWorkspaceDefaultsKey)) == "web:ws1")
        #expect(defaults.string(forKey: store.scopedDefaultsKey(AppStore.lastSessionDefaultsKey)) == nil)
        #expect(auxScene.selectedWorkspaceJid == "web:ws2")
        #expect(auxScene.selectedSessionId == "s2")
        #expect(auxScene.composerText == "sibling-draft")
        #expect(auxScene.composerFollowUpMode == .steer)
    }

    #if DEBUG
    @Test("Mid-openAsync server user.id recreation fences out the stale disk LocalStore, wipes u1 SQLite rows, and migrates in-flight u2 writes onto the reopened disk store")
    func midOpenAsyncUserIdRecreationFencesStaleDiskStoreAndMigratesInFlightWrites() async throws {
        let suite = "io.happyclaw.tests.mid-open-race.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let localRoot = tempRoot.appendingPathComponent("localstore", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempRoot)
        }

        let server = "https://mid-open-race.example"
        let account = try AccountIdentityKey(serverURL: server, userId: "alice")

        // Seed stale `u1` SQLite state on disk before cold-launch mount begins.
        do {
            let seededU1 = try LocalStore.open(account: account, rootDirectory: localRoot)
            let router = EventRouter()
            await router.attach(localStore: seededU1)
            try await router.commitOutboxUpsert(
                LocalOutboxEntry(
                    clientMessageId: "u1-disk-stale",
                    sessionKey: "web:ws-u1#agent:s-u1",
                    content: "stale u1 outbox must never drain under u2",
                    timestamp: "2026-12-09T00:00:00Z"
                )
            )
            try await router.commitMessagesPage(
                sessionKey: "web:ws-u1#agent:s-u1",
                messages: [
                    ChatMessage(
                        id: "m-u1",
                        chatJid: "web:ws-u1#agent:s-u1",
                        sender: "bot",
                        senderName: "Bot",
                        content: "U1 secret transcript",
                        timestamp: "2026-12-09T00:00:01Z",
                        isFromMe: false,
                        ingestSequence: 1
                    ),
                ]
            )
            await router.stop()
            try seededU1.close()
        }

        let env = AppEnvironment(
            keychain: SessionTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: tempRoot.appendingPathComponent("cache", isDirectory: true),
            localStoreRootDirectory: localRoot,
            outboxDirectory: tempRoot.appendingPathComponent("outbox", isDirectory: true),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .restoring,
            serverURL: server,
            username: "alice"
        )
        let store = session.store
        store.activateIdentity(serverURL: server, username: "alice")
        defaults.set("u1", forKey: store.scopedDefaultsKey(AppStore.lastUserIdDefaultsKey))
        store.sharedData.cachedAccountUserId = "u1"

        let openGate = FirstInvocationGate()
        session.localStoreOpenBeforeReturnHook = {
            await openGate.interceptIfFirstInvocation()
        }

        let mountTask = Task { @MainActor in
            _ = await session.mountLocalStoreIfNeeded(
                rootDirectory: localRoot,
                cacheDirectory: nil,
                allowDiskOpen: true
            )
        }
        await openGate.waitUntilFirstInvocationEntered()
        #expect(session.isMountingLocalStore)

        // `/api/auth/me` resolves `u2` while `LocalStore.openAsync` is still suspended on `u1`'s SQLite pool!
        store.reconcileAuthenticatedAccountUser(
            UserPublic(id: "u2", username: "alice", displayName: "Alice 2", role: "admin")
        )
        #expect(session.localStore?.databaseURL == nil)
        #expect(store.hasPersistedPendingLocalStoreDiskWipe())

        session.activeEventRouter.enqueueOutboxUpsert(
            LocalOutboxEntry(
                clientMessageId: "u2-mid-mount-outbox",
                sessionKey: "web:ws-u2#agent:s-u2",
                content: "authored by u2 while initial disk open was in flight",
                timestamp: "2026-12-09T01:00:00Z"
            )
        )
        session.activeEventRouter.enqueueMessagesPageCommit(
            sessionKey: "web:ws-u2#agent:s-u2",
            messages: [
                ChatMessage(
                    id: "m-u2",
                    chatJid: "web:ws-u2#agent:s-u2",
                    sender: "alice",
                    senderName: "Alice 2",
                    content: "U2 fresh message",
                    timestamp: "2026-12-09T01:00:01Z",
                    isFromMe: true,
                    ingestSequence: 1
                ),
            ]
        )

        await openGate.releaseFirstInvocation()
        await mountTask.value
        await session.activeEventRouter.drainPendingWrites()

        #expect(session.localStore?.databaseURL != nil)
        #expect(!store.hasPersistedPendingLocalStoreDiskWipe())
        let reader = try #require(session.localStoreReader)
        #expect(try await reader.fetchOutbox().map(\.clientMessageId) == ["u2-mid-mount-outbox"])
        #expect(try await reader.fetchMessages(sessionKey: "web:ws-u1#agent:s-u1").isEmpty)
        #expect(try await reader.fetchMessages(sessionKey: "web:ws-u2#agent:s-u2").map(\.id) == ["m-u2"])

        await session.closeAndWait(reason: .switchAccount)
    }

    @Test("Disk wipe failure during user.id recreation fails closed onto an isolated in-memory LocalStore and retries the disk wipe on subsequent cold mounts until clean")
    func diskWipeFailureFailsClosedToInMemoryAndRecoversOnNextColdMount() async throws {
        let suite = "io.happyclaw.tests.fail-closed-wipe.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let localRoot = tempRoot.appendingPathComponent("localstore", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempRoot)
        }

        let server = "https://fail-closed-wipe.example"
        let account = try AccountIdentityKey(serverURL: server, userId: "alice")
        let initialDiskStore = try LocalStore.open(account: account, rootDirectory: localRoot)

        let env1 = AppEnvironment(
            keychain: SessionTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: tempRoot.appendingPathComponent("cache", isDirectory: true),
            localStoreRootDirectory: localRoot,
            outboxDirectory: tempRoot.appendingPathComponent("outbox", isDirectory: true),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let (_, session1) = env1.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: server,
            username: "alice",
            localStore: initialDiskStore
        )
        let store1 = session1.store
        store1.activateIdentity(serverURL: server, username: "alice")
        store1.reconcileAuthenticatedAccountUser(
            UserPublic(id: "u1", username: "alice", displayName: "Alice 1", role: "admin")
        )
        try await session1.activeEventRouter.commitOutboxUpsert(
            LocalOutboxEntry(
                clientMessageId: "u1-unwiped-secret",
                sessionKey: "web:ws1#agent:s1",
                content: "u1 secret outbox",
                timestamp: "2026-12-09T00:00:00Z"
            )
        )

        // Inject a filesystem wipe failure during u1 -> u2 reset.
        session1.localStoreWipeOverride = { staleStore in
            try? staleStore.close()
            throw NSError(
                domain: "io.happyclaw.test",
                code: 13,
                userInfo: [NSLocalizedDescriptionKey: "simulated disk wipe failure"]
            )
        }

        store1.reconcileAuthenticatedAccountUser(
            UserPublic(id: "u2", username: "alice", displayName: "Alice 2", role: "admin")
        )
        session1.activeEventRouter.enqueueOutboxUpsert(
            LocalOutboxEntry(
                clientMessageId: "u2-isolated-memory",
                sessionKey: "web:ws2#agent:s2",
                content: "u2 safe in-memory outbox",
                timestamp: "2026-12-09T01:00:00Z"
            )
        )
        await session1.userChangeLocalStoreResetTask?.value
        await session1.activeEventRouter.drainPendingWrites()

        // Must fail closed: never reopen `u1`'s unwiped disk SQLite database, and persist the pending wipe marker.
        #expect(session1.localStore?.databaseURL == nil)
        #expect(store1.hasPersistedPendingLocalStoreDiskWipe())
        let reader1 = try #require(session1.localStoreReader)
        #expect(try await reader1.fetchOutbox().map(\.clientMessageId) == ["u2-isolated-memory"])
        await session1.closeAndWait(reason: .switchAccount)

        // Cold relaunch #1 while filesystem fault persists: must also fail closed in memory without exposing `u1`.
        let env2 = AppEnvironment(
            keychain: SessionTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: tempRoot.appendingPathComponent("cache", isDirectory: true),
            localStoreRootDirectory: localRoot,
            outboxDirectory: tempRoot.appendingPathComponent("outbox", isDirectory: true),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let (_, session2a) = env2.replaceSession(
            reason: .switchAccount,
            state: .restoring,
            serverURL: server,
            username: "alice"
        )
        session2a.store.activateIdentity(serverURL: server, username: "alice")
        session2a.localStoreWipeOverride = { staleStore in
            try? staleStore.close()
            throw NSError(
                domain: "io.happyclaw.test",
                code: 13,
                userInfo: [NSLocalizedDescriptionKey: "simulated pre-mount disk wipe failure"]
            )
        }
        _ = await session2a.mountLocalStoreIfNeeded(
            rootDirectory: localRoot,
            cacheDirectory: nil,
            allowDiskOpen: true
        )
        #expect(session2a.localStore?.databaseURL == nil)
        #expect(session2a.store.hasPersistedPendingLocalStoreDiskWipe())
        #expect(try await session2a.localStoreReader?.fetchOutbox().isEmpty == true)
        await session2a.closeAndWait(reason: .switchAccount)

        // Cold relaunch #2 after filesystem fault clears: wipes `u1`'s stale disk SQLite store and mounts clean on disk.
        let (_, session2b) = env2.replaceSession(
            reason: .switchAccount,
            state: .restoring,
            serverURL: server,
            username: "alice"
        )
        session2b.store.activateIdentity(serverURL: server, username: "alice")
        _ = await session2b.mountLocalStoreIfNeeded(
            rootDirectory: localRoot,
            cacheDirectory: nil,
            allowDiskOpen: true
        )
        #expect(session2b.localStore?.databaseURL != nil)
        #expect(!session2b.store.hasPersistedPendingLocalStoreDiskWipe())
        #expect(try await session2b.localStoreReader?.fetchOutbox().isEmpty == true)
        await session2b.closeAndWait(reason: .switchAccount)
    }

    @Test("Mid-mount teardown, stopped EventRouter, and throwing cutover abort without busy-looping and close candidate LocalStore descriptors")
    func midMountTeardownStoppedRouterAndCutoverThrowExitWithoutBusyLoopOrSQLiteDescriptorLeak() async throws {
        let suite = "io.happyclaw.tests.mount-abort-leak.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let localRoot = tempRoot.appendingPathComponent("localstore", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempRoot)
        }

        let env = AppEnvironment(
            keychain: SessionTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: tempRoot.appendingPathComponent("cache", isDirectory: true),
            localStoreRootDirectory: localRoot,
            outboxDirectory: tempRoot.appendingPathComponent("outbox", isDirectory: true),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )

        // Case A: concurrent `session.close(...)` while `LocalStore.openAsync` is in flight aborts in 1 pass and closes candidate.
        let serverA = "https://mount-close.example"
        let accountA = try AccountIdentityKey(serverURL: serverA, userId: "alice")
        let (_, sessionA) = env.replaceSession(
            reason: .switchAccount,
            state: .restoring,
            serverURL: serverA,
            username: "alice"
        )
        sessionA.store.activateIdentity(serverURL: serverA, username: "alice")
        let openCounterA = LockedBox<Int>(0)
        let gateA = FirstInvocationGate()
        sessionA.localStoreOpenBeforeReturnHook = {
            openCounterA.withLock { $0 += 1 }
            await gateA.interceptIfFirstInvocation()
        }
        let mountTaskA = Task { @MainActor in
            await sessionA.mountLocalStoreIfNeeded(rootDirectory: localRoot, cacheDirectory: nil, allowDiskOpen: true)
        }
        await gateA.waitUntilFirstInvocationEntered()
        let closeTaskA = sessionA.close(reason: .signOut(forceDiscardOutbox: true))
        await gateA.releaseFirstInvocation()
        let outcomeA = await mountTaskA.value
        await closeTaskA.value
        #expect(outcomeA == nil)
        #expect(sessionA.localStore == nil)
        #expect(openCounterA.withLock { $0 } == 1)
        let verifyA = try LocalStore.open(account: accountA, rootDirectory: localRoot)
        #expect(try await verifyA.end(.signOut(forceDiscardOutbox: true)) == .deletedDirectory)

        // Case B: stopped `EventRouter` during mount aborts immediately without busy-looping and closes candidate.
        let serverB = "https://mount-stopped-router.example"
        let accountB = try AccountIdentityKey(serverURL: serverB, userId: "alice")
        let (_, sessionB) = env.replaceSession(
            reason: .switchAccount,
            state: .restoring,
            serverURL: serverB,
            username: "alice"
        )
        sessionB.store.activateIdentity(serverURL: serverB, username: "alice")
        let openCounterB = LockedBox<Int>(0)
        let gateB = FirstInvocationGate()
        sessionB.localStoreOpenBeforeReturnHook = {
            openCounterB.withLock { $0 += 1 }
            await gateB.interceptIfFirstInvocation()
        }
        let mountTaskB = Task { @MainActor in
            await sessionB.mountLocalStoreIfNeeded(rootDirectory: localRoot, cacheDirectory: nil, allowDiskOpen: true)
        }
        await gateB.waitUntilFirstInvocationEntered()
        await sessionB.activeEventRouter.stop()
        await gateB.releaseFirstInvocation()
        let outcomeB = await mountTaskB.value
        #expect(outcomeB == nil)
        #expect(sessionB.localStore == nil)
        #expect(openCounterB.withLock { $0 } == 1)
        await sessionB.closeAndWait(reason: .switchAccount)
        let verifyB = try LocalStore.open(account: accountB, rootDirectory: localRoot)
        #expect(try await verifyB.end(.signOut(forceDiscardOutbox: true)) == .deletedDirectory)

        // Case C: `cutoverTemporaryInMemoryStore` throwing closes `candidate` cleanly and falls back without descriptor leak.
        let serverC = "https://mount-cutover-throw.example"
        let accountC = try AccountIdentityKey(serverURL: serverC, userId: "alice")
        let (_, sessionC) = env.replaceSession(
            reason: .switchAccount,
            state: .restoring,
            serverURL: serverC,
            username: "alice"
        )
        sessionC.store.activateIdentity(serverURL: serverC, username: "alice")
        defaults.set("u1", forKey: sessionC.store.scopedDefaultsKey(AppStore.lastUserIdDefaultsKey))
        sessionC.store.sharedData.cachedAccountUserId = "u1"
        let openCounterC = LockedBox<Int>(0)
        let gateC = FirstInvocationGate()
        sessionC.localStoreOpenBeforeReturnHook = { [weak sessionC] in
            let pass = openCounterC.withLock { count -> Int in
                count += 1
                return count
            }
            if pass == 1 {
                await gateC.interceptIfFirstInvocation()
            } else if pass == 2 {
                // Close `existingTemp` right before `cutoverTemporaryInMemoryStore` reads it so cutover throws.
                await MainActor.run {
                    try? sessionC?.localStore?.close()
                }
            }
        }
        let mountTaskC = Task { @MainActor in
            await sessionC.mountLocalStoreIfNeeded(rootDirectory: localRoot, cacheDirectory: nil, allowDiskOpen: true)
        }
        await gateC.waitUntilFirstInvocationEntered()
        sessionC.store.reconcileAuthenticatedAccountUser(
            UserPublic(id: "u2", username: "alice", displayName: "Alice 2", role: "admin")
        )
        await gateC.releaseFirstInvocation()
        let outcomeC = await mountTaskC.value
        if case .failedFallbackToLegacyBlob = outcomeC {
            // Expected fallback outcome when cutover throws.
        } else {
            Issue.record("Expected .failedFallbackToLegacyBlob when cutover throws, got \(String(describing: outcomeC))")
        }
        #expect(openCounterC.withLock { $0 } == 2)
        // Candidate disk SQLite pool from pass 2 must have been closed when cutover threw; mount stays off disk.
        #expect(sessionC.localStore?.databaseURL == nil)
        await sessionC.closeAndWait(reason: .switchAccount)
        let verifyC = try LocalStore.open(account: accountC, rootDirectory: localRoot)
        #expect(try await verifyC.end(.signOut(forceDiscardOutbox: true)) == .deletedDirectory)
    }

    @Test("In-memory LocalStore fallback open failure emits diagnostic on mid-mount and mounted user-id resets without leaking u1 data, and recovers on next mount")
    func inMemoryFallbackOpenFailureEmitsDiagnosticAndRecoversOnNextMount() async throws {
        struct InjectedInMemoryOpenError: LocalizedError {
            var errorDescription: String? { "simulated in-memory SQLite open failure" }
        }

        let suite = "io.happyclaw.tests.inmem-open-fail.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let localRoot = tempRoot.appendingPathComponent("localstore", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempRoot)
        }

        let env = AppEnvironment(
            keychain: SessionTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: tempRoot.appendingPathComponent("cache", isDirectory: true),
            localStoreRootDirectory: localRoot,
            outboxDirectory: tempRoot.appendingPathComponent("outbox", isDirectory: true),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )

        // Part 1: Mid-mount `user.id` change when temporary in-memory `LocalStore` open throws.
        let serverMid = "https://inmem-fail-mid.example"
        let accountMid = try AccountIdentityKey(serverURL: serverMid, userId: "alice")
        do {
            let seededU1 = try LocalStore.open(account: accountMid, rootDirectory: localRoot)
            let router = EventRouter()
            await router.attach(localStore: seededU1)
            try await router.commitOutboxUpsert(
                LocalOutboxEntry(
                    clientMessageId: "u1-mid-secret",
                    sessionKey: "web:ws1#agent:s1",
                    content: "u1 stale outbox",
                    timestamp: "2026-12-10T00:00:00Z"
                )
            )
            await router.stop()
            try seededU1.close()
        }

        let (_, sessionMid) = env.replaceSession(
            reason: .switchAccount,
            state: .restoring,
            serverURL: serverMid,
            username: "alice"
        )
        sessionMid.store.activateIdentity(serverURL: serverMid, username: "alice")
        defaults.set("u1", forKey: sessionMid.store.scopedDefaultsKey(AppStore.lastUserIdDefaultsKey))
        sessionMid.store.sharedData.cachedAccountUserId = "u1"
        sessionMid.inMemoryLocalStoreOpenOverride = { _ in
            throw InjectedInMemoryOpenError()
        }
        let midGate = FirstInvocationGate()
        sessionMid.localStoreOpenBeforeReturnHook = {
            await midGate.interceptIfFirstInvocation()
        }

        let capturedMid = LockedEvents()
        let midFlowTask = HCDiagnosticSink.withScopedHandler({ capturedMid.append($0) }) {
            Task { @MainActor in
                let mountTask = Task { @MainActor in
                    await sessionMid.mountLocalStoreIfNeeded(
                        rootDirectory: localRoot,
                        cacheDirectory: nil,
                        allowDiskOpen: true
                    )
                }
                await midGate.waitUntilFirstInvocationEntered()
                sessionMid.store.reconcileAuthenticatedAccountUser(
                    UserPublic(id: "u2", username: "alice", displayName: "Alice 2", role: "admin")
                )
                #expect(sessionMid.localStore == nil)
                #expect(sessionMid.store.hasPersistedPendingLocalStoreDiskWipe())
                #expect(capturedMid.events.contains {
                    $0.level == .error
                        && $0.title == "Failed to open temporary in-memory LocalStore during mid-mount user-id change"
                        && $0.detail?.contains("simulated in-memory SQLite open failure") == true
                })

                // Once `openAsync` resumes, the epoch fence wipes `u1`'s disk SQLite file and mounts a clean disk store for `u2`.
                await midGate.releaseFirstInvocation()
                _ = await mountTask.value
            }
        }
        await midFlowTask.value

        #expect(sessionMid.localStore?.databaseURL != nil)
        #expect(!sessionMid.store.hasPersistedPendingLocalStoreDiskWipe())
        let midOutbox = try await #require(sessionMid.localStoreReader).fetchOutbox()
        #expect(midOutbox.isEmpty)

        // Part 2: Already-mounted `user.id` change when temporary in-memory `LocalStore` open throws
        // AND disk wipe initially fails -> degrades cleanly to `localStore == nil` with `pendingLocalStoreDiskWipe`
        // still enforced, then recovers on the next `mountLocalStoreIfNeeded` once transient errors clear.
        sessionMid.localStoreWipeOverride = { _ in
            throw InjectedInMemoryOpenError()
        }
        let capturedMounted = LockedEvents()
        let mountedResetTask = HCDiagnosticSink.withScopedHandler({ capturedMounted.append($0) }) {
            Task { @MainActor in
                sessionMid.store.reconcileAuthenticatedAccountUser(
                    UserPublic(id: "u3", username: "alice", displayName: "Alice 3", role: "admin")
                )
                #expect(sessionMid.localStore == nil)
                await sessionMid.userChangeLocalStoreResetTask?.value
            }
        }
        await mountedResetTask.value
        #expect(capturedMounted.events.contains {
            $0.level == .error
                && $0.title == "Failed to open temporary in-memory LocalStore during user-id change reset"
                && $0.detail?.contains("simulated in-memory SQLite open failure") == true
        })
        #expect(sessionMid.store.hasPersistedPendingLocalStoreDiskWipe())
        #expect(sessionMid.localStore == nil)

        // Clear transient overrides: next `mountLocalStoreIfNeeded` executes the persisted disk wipe and recovers.
        sessionMid.inMemoryLocalStoreOpenOverride = nil
        sessionMid.localStoreWipeOverride = nil
        sessionMid.localStoreOpenBeforeReturnHook = nil
        _ = await sessionMid.mountLocalStoreIfNeeded(
            rootDirectory: localRoot,
            cacheDirectory: nil,
            allowDiskOpen: true
        )
        #expect(sessionMid.localStore?.databaseURL != nil)
        #expect(!sessionMid.store.hasPersistedPendingLocalStoreDiskWipe())

        // Part 3: If `cutoverTemporaryInMemoryStore` returns `false` while the epoch has not changed
        // and the session is not closed, emit an explicit warning diagnostic and stay safely in memory.
        sessionMid.userChangeLocalStoreResetBeforeReopenHook = { [weak sessionMid] in
            await MainActor.run {
                _ = sessionMid?.activeEventRouter.resetForAccountUserChange(temporaryStore: nil)
            }
        }
        let capturedDeclinedCutover = LockedEvents()
        let declinedCutoverTask = HCDiagnosticSink.withScopedHandler({ capturedDeclinedCutover.append($0) }) {
            Task { @MainActor in
                sessionMid.store.reconcileAuthenticatedAccountUser(
                    UserPublic(id: "u4", username: "alice", displayName: "Alice 4", role: "admin")
                )
                await sessionMid.userChangeLocalStoreResetTask?.value
            }
        }
        await declinedCutoverTask.value
        sessionMid.userChangeLocalStoreResetBeforeReopenHook = nil
        #expect(sessionMid.localStore != nil)
        #expect(sessionMid.localStore?.databaseURL == nil)
        #expect(capturedDeclinedCutover.events.contains {
            $0.level == .warning
                && $0.title == "Declined temporary in-memory LocalStore cutover after user-id reset; staying in memory"
        })

        // Part 4: Chained mid-reset user-id epoch supersession (`u5 -> u6` triggered before `u5` reopens
        // disk SQLite) must transfer `u5`'s temporary in-memory store cleanly to `u6`'s reset task as
        // `oldStore` without premature/double close errors, then cut over `u6`'s writes to disk.
        let didTriggerChainedReset = LockedFlag()
        sessionMid.userChangeLocalStoreResetBeforeReopenHook = { [weak sessionMid] in
            guard didTriggerChainedReset.setIfFalse() else { return }
            await MainActor.run {
                sessionMid?.activeEventRouter.enqueueLastSelectedSessionKeyCommit("web:ws-u5#agent:s-u5")
                sessionMid?.store.reconcileAuthenticatedAccountUser(
                    UserPublic(id: "u6", username: "alice", displayName: "Alice 6", role: "admin")
                )
                sessionMid?.activeEventRouter.enqueueLastSelectedSessionKeyCommit("web:ws-u6#agent:s-u6")
            }
        }
        let capturedChainedReset = LockedEvents()
        let chainedResetTask = HCDiagnosticSink.withScopedHandler({ capturedChainedReset.append($0) }) {
            Task { @MainActor in
                sessionMid.store.reconcileAuthenticatedAccountUser(
                    UserPublic(id: "u5", username: "alice", displayName: "Alice 5", role: "admin")
                )
                while let activeReset = sessionMid.userChangeLocalStoreResetTask {
                    await activeReset.value
                    if sessionMid.userChangeLocalStoreResetTask == activeReset {
                        break
                    }
                }
                await sessionMid.activeEventRouter.drainPendingWrites()
            }
        }
        await chainedResetTask.value
        sessionMid.userChangeLocalStoreResetBeforeReopenHook = nil
        #expect(capturedChainedReset.events.allSatisfy { $0.level != .error })
        #expect(sessionMid.localStore?.databaseURL != nil)
        let chainedSyncState = try await #require(sessionMid.localStoreReader).fetchSyncState()
        #expect(chainedSyncState.lastSelectedSessionKey == "web:ws-u6#agent:s-u6")

        await sessionMid.closeAndWait(reason: .signOut(forceDiscardOutbox: true))
    }
    #endif

    @Test("Workspace refresh reloads active session hydration metadata even when messages are already loaded, and loads workspace model options for 0-session workspaces")
    func refreshWorkspacesReloadsActiveSessionMetadataAndZeroSessionWorkspaceModelOptions() async throws {
        let requestedPaths = LockedRequestCounter()
        let transport = ClosureHTTPTransport { request in
            let path = request.url?.path ?? ""
            requestedPaths.record(path)
            let ok = { (json: String) in
                (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
            if path == "/api/groups" {
                return ok("""
                {
                  "groups": {
                    "web:ws1": {"name": "WS1", "folder": "ws1", "is_my_home": true},
                    "web:ws-empty": {"name": "Empty", "folder": "empty", "is_my_home": false}
                  }
                }
                """)
            }
            if path.hasPrefix("/api/groups/"), path.hasSuffix("/agents") {
                let rawJid = String(path.dropFirst("/api/groups/".count).dropLast("/agents".count))
                let jid = rawJid.removingPercentEncoding ?? rawJid
                if jid == "web:ws1" {
                    return ok(#"{"agents":[{"id":"s1","name":"Primary","status":"idle","created_at":"2026-12-09T00:00:00Z"}],"hasMore":false}"#)
                }
                return ok(#"{"agents":[],"hasMore":false}"#)
            }
            if path.hasSuffix("/sessions/s1/hydrate") {
                return ok("""
                {
                  "messages": [
                    {
                      "id": "m-refreshed",
                      "chat_jid": "web:ws1#agent:s1",
                      "sender": "bot",
                      "sender_name": "Bot",
                      "content": "Refreshed body",
                      "timestamp": "2026-12-09T02:00:00Z",
                      "is_from_me": false
                    }
                  ],
                  "hasMore": false,
                  "followUps": [
                    {
                      "id": "fu-1",
                      "chat_jid": "web:ws1#agent:s1",
                      "sender": "alice",
                      "sender_name": "Alice",
                      "content": "Queued follow-up",
                      "timestamp": "2026-12-09T02:01:00Z",
                      "delivery_status": "queued"
                    }
                  ],
                  "modelSelection": {
                    "selectedModelConfigId": "conn-1",
                    "selectedModel": "claude-opus-4-6",
                    "selectedEffort": "high",
                    "options": [
                      {
                        "id": "conn-1",
                        "name": "Anthropic",
                        "kind": "anthropic",
                        "model": "claude-opus-4-6",
                        "usable": true
                      }
                    ]
                  },
                  "contextUsage": null
                }
                """)
            }
            if path.hasSuffix("/model-options") {
                return ok("""
                {
                  "options": [
                    {
                      "id": "conn-empty",
                      "name": "Anthropic Empty WS",
                      "kind": "anthropic",
                      "model": "claude-sonnet-4-6",
                      "usable": true
                    }
                  ]
                }
                """)
            }
            return ok(#"{"items":[]}"#)
        }

        let (env, defaults, suite) = try makeEnvironment(transport: transport)
        defer { defaults.removePersistentDomain(forName: suite) }

        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://refresh-metadata.example",
            username: "alice"
        )
        let store = session.store
        store.activateIdentity(serverURL: "https://refresh-metadata.example", username: "alice")
        store.apiClient = store.makeAPIClient(baseURL: URL(string: "https://refresh-metadata.example")!, sessionToken: "tok")
        store.reconcileAuthenticatedAccountUser(
            UserPublic(id: "u1", username: "alice", displayName: "Alice", role: "admin")
        )
        store.connectionState = .connected(demo: false)
        store.workspaces = [
            WorkspaceGroup(jid: "web:ws1", name: "WS1", folder: "ws1", isMyHome: true),
            WorkspaceGroup(jid: "web:ws-empty", name: "Empty", folder: "empty"),
        ]
        store.sessionsByWorkspace["web:ws1"] = [
            SessionInfo(id: "s1", name: "Primary", status: "idle", createdAt: "2026-12-09T00:00:00Z"),
        ]
        store.sessionsByWorkspace["web:ws-empty"] = []

        // Pre-populate live (non-placeholder) messages for `s1` so `messagesBySessionKey` is already non-nil.
        store.messagesBySessionKey["web:ws1#agent:s1"] = [
            ChatMessage(
                id: "m-stale",
                chatJid: "web:ws1#agent:s1",
                sender: "bot",
                senderName: "Bot",
                content: "Stale body",
                timestamp: "2026-12-09T00:00:00Z",
                isFromMe: false
            ),
        ]

        let mainScene = env.makeSceneSession(isMainWindow: true)
        await mainScene.selectSession(workspaceJid: "web:ws1", sessionId: "s1", switchToChat: true, loadContent: false)

        let emptyScene = env.makeSceneSession(isMainWindow: false)
        emptyScene.selectedWorkspaceJid = "web:ws-empty"
        emptyScene.selectedSessionId = nil
        emptyScene.composerText = "draft-in-empty-workspace"

        await store.refreshWorkspaces()

        #expect(store.messagesBySessionKey["web:ws1#agent:s1"]?.map(\.id) == ["m-refreshed"])
        #expect(store.followUpsBySessionKey["web:ws1#agent:s1"]?.map(\.id) == ["fu-1"])
        #expect(store.modelSelectionBySessionKey["web:ws1#agent:s1"]?.selectedModel == "claude-opus-4-6")
        #expect(store.modelOptionsByWorkspace["web:ws-empty"]?.map(\.model) == ["claude-sonnet-4-6"])
        let paths = requestedPaths.allPaths
        #expect(paths.filter { $0.contains("/sessions/s1/hydrate") }.count == 1)
        #expect(paths.filter { $0.hasSuffix("/model-options") }.count == 1)
    }
}

#if DEBUG
private actor FirstInvocationGate {
    private var invocationCount = 0
    private var firstEntered = false
    private var enteredWaiter: CheckedContinuation<Void, Never>?
    private var firstReleased = false
    private var releaseWaiter: CheckedContinuation<Void, Never>?

    func interceptIfFirstInvocation() async {
        invocationCount += 1
        guard invocationCount == 1 else { return }
        firstEntered = true
        enteredWaiter?.resume()
        enteredWaiter = nil
        if firstReleased { return }
        await withCheckedContinuation { releaseWaiter = $0 }
    }

    func waitUntilFirstInvocationEntered() async {
        if firstEntered { return }
        await withCheckedContinuation { enteredWaiter = $0 }
    }

    func releaseFirstInvocation() {
        firstReleased = true
        releaseWaiter?.resume()
        releaseWaiter = nil
    }
}
#endif

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    func setTrue() { lock.withLock { flag = true } }
    func setIfFalse() -> Bool {
        lock.withLock {
            guard !flag else { return false }
            flag = true
            return true
        }
    }
    var value: Bool { lock.withLock { flag } }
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
