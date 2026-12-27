import Foundation
import HappyClawCore
import HappyClawDiagnostics
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures
import HappyClawFeatureSupport

private final class Stage1InMemoryKeychain: CredentialStoring, @unchecked Sendable {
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

private final class Stage1Clock: @unchecked Sendable {
    private let lock = NSLock()
    private var current = Date(timeIntervalSince1970: 1_765_000_000)

    var now: Date { lock.withLock { current } }

    func advance(_ seconds: TimeInterval) {
        lock.withLock { current = current.addingTimeInterval(seconds) }
    }
}

private final class Stage1RequestRecorder: @unchecked Sendable {
    struct Entry: Sendable {
        let method: String
        let path: String
        let query: String?
        let bodyText: String
    }

    private let lock = NSLock()
    private var entries: [Entry] = []

    func record(_ request: URLRequest) {
        let body = request.httpBody.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let entry = Entry(
            method: request.httpMethod ?? "GET",
            path: request.url?.path ?? "",
            query: request.url?.query,
            bodyText: body
        )
        lock.withLock { entries.append(entry) }
    }

    var all: [Entry] { lock.withLock { entries } }

    func clear() { lock.withLock { entries.removeAll() } }
}

private final class Stage1DiagnosticCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var titles: [String] = []

    func record(title: String) {
        lock.withLock { titles.append(title) }
    }

    var allTitles: [String] { lock.withLock { titles } }
}

private final class Stage1AtomicBool: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Bool

    init(_ initial: Bool) {
        self.value = initial
    }

    func get() -> Bool { lock.withLock { value } }
    func set(_ newValue: Bool) { lock.withLock { value = newValue } }
}

@Suite("Stage 1 Gate Integration: EventRouter (#111) + SyncCoordinator (#80) + LocalStore (#113)")
@MainActor
struct Stage1IntegrationTests {
    private func makeTempDirectory(_ label: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-stage1-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func settle(_ condition: () -> Bool, maxYields: Int = 500) async {
        for _ in 0..<maxYields where !condition() {
            await Task.yield()
        }
    }

    private func okJSON(_ url: URL, _ body: String) -> (Data, HTTPURLResponse) {
        (
            Data(body.utf8),
            HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        )
    }

    @Test("SyncCoordinator foreground resync refreshes workspaces & sessions (S6), <= 1 REST per domain, AppLock unlock = 0 REST, and push tap avoids P0-4 duplicate fetch")
    func syncCoordinatorResyncsDirectoryAndRespectsDomainBudgets() async throws {
        let clock = Stage1Clock()
        let recorder = Stage1RequestRecorder()
        let localRoot = try makeTempDirectory("sync-s6-db")
        let cacheRoot = try makeTempDirectory("sync-s6-cache")
        defer {
            try? FileManager.default.removeItem(at: localRoot)
            try? FileManager.default.removeItem(at: cacheRoot)
        }

        let transport = ClosureHTTPTransport { request in
            recorder.record(request)
            let url = request.url!
            let path = url.path
            if path == "/api/groups" {
                return (
                    Data(#"""
                    {
                      "groups": {
                        "web:w1": { "name": "Workspace One", "folder": "w1", "is_home": true }
                      },
                      "sessions_by_group": {
                        "web:w1": [
                          { "id": "s1", "name": "Session 1", "status": "idle", "created_at": "2026-12-09T09:00:00Z" },
                          { "id": "s2", "name": "New Background Session", "status": "idle", "created_at": "2026-12-09T10:00:00Z" }
                        ]
                      }
                    }
                    """#.utf8),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            if path.hasSuffix("/messages") {
                return (
                    Data(#"""
                    {
                      "messages": [
                        { "id": "m-sync-1", "chat_jid": "web:w1#agent:s2", "sender": "assistant", "sender_name": "HappyClaw", "content": "Synced reply", "timestamp": "2026-12-09T10:01:00Z", "is_from_me": true, "ingest_sequence": 1 }
                      ],
                      "hasMore": false
                    }
                    """#.utf8),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            if path.hasSuffix("/follow-ups") {
                return (
                    Data(#"{"items":[]}"#.utf8),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            if path.hasSuffix("/context-usage") {
                return (
                    Data(#"{"usedTokens":12,"maxTokens":200}"#.utf8),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            return (
                Data(#"{"items":[]}"#.utf8),
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }

        let suite = "io.happyclaw.stage1.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let env = AppEnvironment(
            keychain: Stage1InMemoryKeychain(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheRoot,
            localStoreRootDirectory: localRoot,
            now: { clock.now },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )

        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://sync.example",
            username: "alice"
        )
        session.store.apiClient = session.store.makeAPIClient(
            baseURL: URL(string: "https://sync.example")!,
            sessionToken: "tok"
        )
        session.store.connectionState = .connected(demo: false)
        session.store.activateIdentity(serverURL: "https://sync.example", username: "alice")
        _ = await session.mountLocalStoreIfNeeded(
            rootDirectory: localRoot,
            cacheDirectory: nil,
            allowDiskOpen: true
        )
        session.store.workspaces = [WorkspaceGroup(jid: "web:w1", name: "Workspace One", folder: "w1")]
        session.store.sessionsByWorkspace["web:w1"] = [
            SessionInfo(id: "s1", name: "Session 1", status: "idle", createdAt: "2026-12-09T09:00:00Z"),
        ]

        let sceneA = env.makeSceneSession(isMainWindow: true)
        sceneA.updatePhase(.active)
        await sceneA.selectSession(workspaceJid: "web:w1", sessionId: "s1", loadContent: false)
        recorder.clear()

        // Background -> push tap for s2 -> foreground resume.
        sceneA.updatePhase(.background)
        #expect(session.mountedSyncCoordinator.phase == .suspended)
        await env.handlePushDeepLink(PushDeepLinkTarget(workspaceJid: "web:w1", sessionId: "s2"))
        #expect(recorder.all.isEmpty)

        clock.advance(10)
        sceneA.updatePhase(.active)
        await session.mountedSyncCoordinator.activeResyncTask?.value
        await session.activeEventRouter.drainPendingWrites()

        // Verify SyncCoordinator returned to live and ran exactly 1 resync (ResumeCountProbe == 1).
        #expect(session.mountedSyncCoordinator.phase == .live)
        #expect(session.resume.resyncCount == 1)
        #expect(sceneA.selectedSessionId == "s2")

        // Audit S6: workspaces & sessions list refreshed in the same resync pass (new session s2 appeared!).
        #expect(session.store.sessionsByWorkspace["web:w1"]?.map(\.id).contains("s2") == true)
        let persistedSessions = try await session.localStoreReader?.fetchSessions(workspaceJid: "web:w1") ?? []
        #expect(persistedSessions.map(\.session.id).contains("s2"))

        // Strict <= 1 REST request per domain (zero P0-4 duplicate fetches, zero /hydrate).
        let groupFetches = recorder.all.filter { $0.path == "/api/groups" }
        let msgFetchesForS2 = recorder.all.filter { $0.path.hasSuffix("/messages") && ($0.query ?? "").contains("agentId=s2") }
        let followUpFetchesForS2 = recorder.all.filter { $0.path.hasSuffix("/follow-ups") && ($0.query ?? "").contains("s2") }
        let ctxFetchesForS2 = recorder.all.filter { $0.path.hasSuffix("/context-usage") && ($0.query ?? "").contains("agentId=s2") }
        let hydrateFetches = recorder.all.filter { $0.path.contains("/hydrate") }
        #expect(groupFetches.count == 1)
        #expect(msgFetchesForS2.count == 1)
        #expect(followUpFetchesForS2.count == 1)
        #expect(ctxFetchesForS2.count == 1)
        #expect(hydrateFetches.isEmpty)

        // App Lock unlock fires 0 REST calls and does not bump resyncCount.
        recorder.clear()
        NotificationCenter.default.post(name: AppLockCoordinator.didUnlockNotification, object: nil)
        await Task.yield()
        #expect(recorder.all.isEmpty)
        #expect(session.resume.resyncCount == 1)

        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("HCStateCache one-time import populates LocalStore, preserves blobs, and corrupt blob falls back safely with diagnostic")
    func legacyHCStateCacheImportAndCorruptFallback() async throws {
        let clock = Stage1Clock()
        let localRoot = try makeTempDirectory("import-db")
        let cacheRoot = try makeTempDirectory("import-cache")
        let corruptLocalRoot = try makeTempDirectory("import-corrupt-db")
        let corruptCacheRoot = try makeTempDirectory("import-corrupt-cache")
        defer {
            try? FileManager.default.removeItem(at: localRoot)
            try? FileManager.default.removeItem(at: cacheRoot)
            try? FileManager.default.removeItem(at: corruptLocalRoot)
            try? FileManager.default.removeItem(at: corruptCacheRoot)
        }

        let suite = "io.happyclaw.stage1.import.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let serverURL = "https://import.example"
        let username = "alice"
        let ns = AppStore.namespace(serverURL: serverURL, username: username)
        let scopedCache = cacheRoot.appendingPathComponent(ns, isDirectory: true)
        try FileManager.default.createDirectory(at: scopedCache, withIntermediateDirectories: true)

        let ws = WorkspaceGroup(jid: "web:home", name: "Home", folder: "home", isHome: true)
        let sess = SessionInfo(id: "s-legacy", name: "Legacy Thread", status: "idle", createdAt: "2026-12-08T10:00:00Z")
        let sessionKey = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: sess.id)
        let msg = ChatMessage(
            id: "m-legacy-1",
            chatJid: sessionKey,
            sender: "alice",
            senderName: "Alice",
            content: "Imported from HCStateCache",
            timestamp: "2026-12-08T10:05:00Z",
            isFromMe: false,
            ingestSequence: 1
        )
        let msgCacheKey = AppStore.sessionMessagesCacheKey(
            identityNamespace: ns,
            serverURL: serverURL,
            userId: username,
            sessionKey: sessionKey
        )
        HCStateCache.saveSync("workspaces", value: [ws], in: scopedCache)
        HCStateCache.saveSync("sessions_by_workspace", value: [ws.jid: [sess]], in: scopedCache)
        HCStateCache.saveSync(msgCacheKey, value: [msg], in: scopedCache)

        let env = AppEnvironment(
            keychain: Stage1InMemoryKeychain(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: cacheRoot,
            localStoreRootDirectory: localRoot,
            now: { clock.now },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )

        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: serverURL,
            username: username
        )
        session.store.activateIdentity(serverURL: serverURL, username: username)
        session.store.serverURLString = serverURL

        let firstOutcome = await session.mountLocalStoreIfNeeded(
            rootDirectory: localRoot,
            cacheDirectory: scopedCache,
            allowDiskOpen: true
        )
        #expect(firstOutcome == .imported(sessions: 1, messages: 1))
        #expect(try await session.localStoreReader?.hasCompletedLegacyCacheImport() == true)
        #expect(session.store.workspaces.map(\.jid) == ["web:home"])
        #expect(session.store.sessionsByWorkspace["web:home"]?.map(\.id) == ["s-legacy"])
        #expect(session.store.messagesBySessionKey[sessionKey]?.map(\.id) == ["m-legacy-1"])

        // Legacy blob files remain intact on disk as a one-release rollback point.
        let sessionsBlobURL = scopedCache.appendingPathComponent("sessions_by_workspace.json")
        #expect(FileManager.default.fileExists(atPath: sessionsBlobURL.path))

        // Second mount on the same DB returns `.alreadyImported`.
        let secondOutcome = await session.mountLocalStoreIfNeeded(
            rootDirectory: localRoot,
            cacheDirectory: scopedCache,
            allowDiskOpen: true
        )
        #expect(secondOutcome == .alreadyImported)
        await env.closeCurrentSession(reason: .switchAccount)?.value

        // Corrupt legacy sessions blob -> fails import gracefully, records diagnostic, and falls back to valid blobs.
        let corruptScopedCache = corruptCacheRoot.appendingPathComponent(ns, isDirectory: true)
        try FileManager.default.createDirectory(at: corruptScopedCache, withIntermediateDirectories: true)
        HCStateCache.saveSync("workspaces", value: [ws], in: corruptScopedCache)
        try Data("{corrupt-json".utf8).write(to: corruptScopedCache.appendingPathComponent("sessions_by_workspace.json"))

        let diag = Stage1DiagnosticCollector()
        let corruptEnv = AppEnvironment(
            keychain: Stage1InMemoryKeychain(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: corruptCacheRoot,
            localStoreRootDirectory: corruptLocalRoot,
            now: { clock.now },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let (_, corruptSession) = corruptEnv.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: serverURL,
            username: username
        )
        corruptSession.store.activateIdentity(serverURL: serverURL, username: username)
        corruptSession.store.serverURLString = serverURL

        let corruptOutcomeTask = HCDiagnosticSink.withScopedHandler({ event in
            diag.record(title: event.title)
        }) {
            Task { @MainActor in
                await corruptSession.mountLocalStoreIfNeeded(
                    rootDirectory: corruptLocalRoot,
                    cacheDirectory: corruptScopedCache,
                    allowDiskOpen: true
                )
            }
        }
        let corruptOutcome = await corruptOutcomeTask.value
        guard case .failedFallbackToLegacyBlob = corruptOutcome else {
            Issue.record("Expected failedFallbackToLegacyBlob, got \(String(describing: corruptOutcome))")
            return
        }
        #expect(try await corruptSession.localStoreReader?.hasCompletedLegacyCacheImport() == false)
        #expect(diag.allTitles.contains(where: { $0.contains("HCStateCache import failed") }))
        // Fallback to legacy blob still recovers valid `workspaces.json` without blank screen.
        corruptSession.store.hydrateFromDiskCache()
        #expect(corruptSession.store.workspaces.map(\.jid) == ["web:home"])
        await corruptEnv.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("Outbox dual-write survives 401 expiration and auto-sends with same clientMessageId on re-login")
    func outboxDualWriteSurvives401AndAutoSendsOnRelogin() async throws {
        let clock = Stage1Clock()
        let localRoot = try makeTempDirectory("outbox401-db")
        let cacheRoot = try makeTempDirectory("outbox401-cache")
        let outboxRoot = try makeTempDirectory("outbox401-legacy")
        defer {
            try? FileManager.default.removeItem(at: localRoot)
            try? FileManager.default.removeItem(at: cacheRoot)
            try? FileManager.default.removeItem(at: outboxRoot)
        }

        let rejectWith401 = Stage1AtomicBool(true)
        let sentClientIds = Stage1RequestRecorder()

        let transport = ClosureHTTPTransport { request in
            let url = request.url!
            let path = url.path
            if path == "/api/messages" && request.httpMethod == "POST" {
                let is401 = rejectWith401.get()
                if is401 {
                    return (
                        Data(#"{"error":"unauthorized"}"#.utf8),
                        HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!
                    )
                }
                sentClientIds.record(request)
                let bodyObj = (try? JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]) ?? [:]
                let cid = (bodyObj["clientMessageId"] as? String) ?? ""
                return (
                    Data(#"{"messageId":"srv-msg-after-relogin","timestamp":"2026-12-09T11:00:00Z","clientMessageId":"\#(cid)"}"#.utf8),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            if path == "/api/groups" {
                return (
                    Data(#"""
                    {
                      "groups": { "web:home": { "name": "Home", "folder": "home", "is_home": true } },
                      "sessions_by_group": {
                        "web:home": [{ "id": "s1", "name": "Main", "status": "idle", "created_at": "2026-12-09T09:00:00Z" }]
                      }
                    }
                    """#.utf8),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            if path.hasSuffix("/messages") {
                return (
                    Data(#"{"messages":[],"hasMore":false}"#.utf8),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                )
            }
            return (
                Data(#"{"configured":false}"#.utf8),
                HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            )
        }

        let suite = "io.happyclaw.stage1.outbox401.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let env = AppEnvironment(
            keychain: Stage1InMemoryKeychain(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheRoot,
            localStoreRootDirectory: localRoot,
            outboxDirectory: outboxRoot,
            isNetworkSatisfied: { true },
            now: { clock.now },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )

        let url = URL(string: "https://relogin.example")!
        let user = UserPublic(id: "u-alice", username: "alice", role: "admin", status: "active")
        let sessionKey = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s1")

        // 1. Sign in as alice and open LocalStore.
        let client1 = env.activeStore.makeAPIClient(baseURL: url, sessionToken: "expired-tok")
        _ = try await env.commitAuthenticatedSession(client: client1, url: url, user: user, token: "expired-tok")
        let session1 = try #require(env.currentSession)
        let outboxDirForAlice = try #require(session1.store.outboxDirectory)

        // 2. Attempt send -> server returns 401 -> session closes with `.expired`, keeping SQLite outbox intact!
        let pendingId = "cid-401-relogin"
        let pending = PendingOutgoingMessage(
            id: pendingId,
            sessionKey: sessionKey,
            content: "Must send after re-login",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-09T10:59:00Z",
            createdAt: clock.now,
            isSending: false
        )
        let deliveredBefore401 = await session1.store.enqueueOutgoing(pending)
        #expect(!deliveredBefore401)
        await settle { env.currentSession == nil && session1.state == .closed }
        #expect(env.currentSession == nil)

        // Clear the legacy JSON outbox to prove SQLite `outbox` table alone preserves & recovers the message!
        HCMessageOutboxStore.clear(in: outboxDirForAlice)

        // Verify SQLite account directory still holds the outbox entry while signed out.
        let identity = try AccountIdentityKey(serverURL: url.absoluteString, userId: user.username)
        let manager = try AccountDirectoryManager(rootDirectory: localRoot)
        #expect(try manager.pendingOutboxCount(for: identity) == 1)

        // 3. Re-authenticate as the same account -> SQLite outbox hydrates and auto-sends with original clientMessageId!
        rejectWith401.set(false)
        let client2 = env.activeStore.makeAPIClient(baseURL: url, sessionToken: "fresh-tok")
        _ = try await env.commitAuthenticatedSession(client: client2, url: url, user: user, token: "fresh-tok")
        let session2 = try #require(env.currentSession)

        await settle { !sentClientIds.all.isEmpty && session2.store.pendingOutgoing.isEmpty }
        await session2.activeEventRouter.drainPendingWrites()

        #expect(sentClientIds.all.count == 1)
        #expect(sentClientIds.all[0].bodyText.contains(pendingId))
        #expect(session2.store.pendingOutgoing.isEmpty)
        #expect(try await session2.localStoreReader?.pendingOutboxCount() == 0)

        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("Account switch A -> B -> A preserves A's session list offline and isolated from B")
    func accountSwitchABARoundTripOfflineVisible() async throws {
        let clock = Stage1Clock()
        let localRoot = try makeTempDirectory("aba-db")
        let cacheRoot = try makeTempDirectory("aba-cache")
        defer {
            try? FileManager.default.removeItem(at: localRoot)
            try? FileManager.default.removeItem(at: cacheRoot)
        }

        let suite = "io.happyclaw.stage1.aba.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let env = AppEnvironment(
            keychain: Stage1InMemoryKeychain(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: cacheRoot,
            localStoreRootDirectory: localRoot,
            now: { clock.now },
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )

        // 1. Account A commits its workspace, session list, and message via EventRouter into SQLite.
        let (_, sessionA1) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://aba.example",
            username: "alice"
        )
        sessionA1.store.activateIdentity(serverURL: "https://aba.example", username: "alice")
        _ = await sessionA1.mountLocalStoreIfNeeded(rootDirectory: localRoot, cacheDirectory: nil, allowDiskOpen: true)

        let wsA = WorkspaceGroup(jid: "web:alice-home", name: "Alice Home", folder: "alice-home", isHome: true)
        let sessA = SessionInfo(id: "a-1", name: "Alice Offline Thread", status: "idle", createdAt: "2026-12-09T09:00:00Z")
        let keyA = SessionAddress.runtimeJid(workspaceJid: wsA.jid, sessionId: sessA.id)
        try await sessionA1.activeEventRouter.commitWorkspacesAndSessions(
            workspaces: [wsA],
            sessions: [LocalSessionRow(workspaceJid: wsA.jid, session: sessA, updatedAt: clock.now)]
        )
        try await sessionA1.activeEventRouter.commitMessagesPage(
            sessionKey: keyA,
            messages: [
                ChatMessage(id: "m-a-1", chatJid: keyA, sender: "alice", senderName: "Alice", content: "Alice saved msg", timestamp: "2026-12-09T09:01:00Z", isFromMe: false, ingestSequence: 1),
            ]
        )
        sessionA1.activeEventRouter.enqueueLastSelectedSessionKeyCommit(keyA)
        await sessionA1.activeEventRouter.drainPendingWrites()

        // 2. Switch to Account B -> B has its own isolated SQLite DB and sees zero Alice data.
        let (closeA1, sessionB) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://aba.example",
            username: "bob"
        )
        await closeA1?.value
        sessionB.store.activateIdentity(serverURL: "https://aba.example", username: "bob")
        _ = await sessionB.mountLocalStoreIfNeeded(rootDirectory: localRoot, cacheDirectory: nil, allowDiskOpen: true)
        #expect(sessionB.store.sessionsByWorkspace["web:alice-home"] == nil)

        let wsB = WorkspaceGroup(jid: "web:bob-home", name: "Bob Home", folder: "bob-home", isHome: true)
        let sessB = SessionInfo(id: "b-1", name: "Bob Thread", status: "idle", createdAt: "2026-12-09T09:05:00Z")
        try await sessionB.activeEventRouter.commitWorkspacesAndSessions(
            workspaces: [wsB],
            sessions: [LocalSessionRow(workspaceJid: wsB.jid, session: sessB, updatedAt: clock.now)]
        )

        // 3. Switch back to Account A OFFLINE (zero network calls) -> Alice's session list & messages are immediately visible!
        let (closeB, sessionA2) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://aba.example",
            username: "alice"
        )
        await closeB?.value
        sessionA2.store.activateIdentity(serverURL: "https://aba.example", username: "alice")
        _ = await sessionA2.mountLocalStoreIfNeeded(rootDirectory: localRoot, cacheDirectory: nil, allowDiskOpen: true)

        #expect(sessionA2.store.workspaces.map(\.jid) == ["web:alice-home"])
        #expect(sessionA2.store.sessionsByWorkspace["web:alice-home"]?.map(\.id) == ["a-1"])
        #expect(sessionA2.store.selectedWorkspaceJid == "web:alice-home")
        #expect(sessionA2.store.selectedSessionId == "a-1")
        #expect(sessionA2.store.messagesBySessionKey[keyA]?.map(\.content) == ["Alice saved msg"])
        #expect(sessionA2.store.sessionsByWorkspace["web:bob-home"] == nil)

        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("Offline cold start renders session list and latest message page directly from SQLite LocalStore with D10 AsyncValueObservation")
    func offlineColdStartRendersFromSQLiteAndObservesUpdates() async throws {
        let clock = Stage1Clock()
        let localRoot = try makeTempDirectory("coldstart-db")
        let cacheRoot = try makeTempDirectory("coldstart-cache")
        defer {
            try? FileManager.default.removeItem(at: localRoot)
            try? FileManager.default.removeItem(at: cacheRoot)
        }

        let serverURL = "https://offline.example"
        let username = "alice"
        let ws = WorkspaceGroup(jid: "web:home", name: "Home", folder: "home", isHome: true)
        let s1 = SessionInfo(id: "s1", name: "Cold Start Chat", status: "idle", createdAt: "2026-12-09T08:00:00Z")
        let s2 = SessionInfo(id: "s2", name: "Second Chat", status: "idle", createdAt: "2026-12-09T08:05:00Z")
        let key1 = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: s1.id)

        // Pre-seed per-account SQLite database directly via EventRouter (zero HCStateCache blobs on disk!).
        let identity = try AccountIdentityKey(serverURL: serverURL, userId: username)
        let seedStore = try LocalStore.open(account: identity, rootDirectory: localRoot, now: clock.now, fileProtectionApplier: { _ in })
        let seedRouter = EventRouter(localStore: seedStore, now: { clock.now })
        try await seedRouter.commitWorkspacesAndSessions(
            workspaces: [ws],
            sessions: [
                LocalSessionRow(workspaceJid: ws.jid, session: s1, updatedAt: clock.now),
                LocalSessionRow(workspaceJid: ws.jid, session: s2, updatedAt: clock.now),
            ]
        )
        try await seedRouter.commitMessagesPage(
            sessionKey: key1,
            messages: [
                ChatMessage(id: "m1", chatJid: key1, sender: "alice", senderName: "Alice", content: "Offline prompt", timestamp: "2026-12-09T08:01:00Z", isFromMe: false, ingestSequence: 1),
                ChatMessage(id: "m2", chatJid: key1, sender: "assistant", senderName: "HappyClaw", content: "Offline answer", timestamp: "2026-12-09T08:01:05Z", isFromMe: true, ingestSequence: 2),
            ]
        )
        seedRouter.enqueueLastSelectedSessionKeyCommit(key1)
        await seedRouter.stop()
        try seedStore.close()

        // Cold-start a brand new AppEnvironment while completely offline!
        let offlineTransport = ClosureHTTPTransport { _ in
            throw URLError(.notConnectedToInternet)
        }
        let creds = ServerCredentials(serverURL: serverURL, username: username, sessionToken: "saved-tok")
        let suite = "io.happyclaw.stage1.coldstart.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let env = AppEnvironment(
            keychain: Stage1InMemoryKeychain(creds),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: offlineTransport,
            stateCacheDirectory: cacheRoot,
            localStoreRootDirectory: localRoot,
            isNetworkSatisfied: { false },
            now: { clock.now },
            autoRestore: true,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )

        // Synchronously created `.restoring` AccountSession on cold start (zero .id remount!).
        let session = try #require(env.currentSession)
        let coldStartID = session.id
        #expect(session.state == .restoring)

        // Wait for async LocalStore open + hydration + offline bootstrap completion.
        await settle {
            session.store.workspaces.count == 1
                && session.store.sessionsByWorkspace["web:home"]?.count == 2
                && session.store.messagesBySessionKey[key1]?.count == 2
                && session.store.needsLiveBootstrapAfterCacheHydration
        }

        // Same AccountSession instance (zero remounts), offline UI renders session list + latest page of messages!
        #expect(env.currentSession?.id == coldStartID)
        #expect(session.store.connectionState == .connected(demo: false))
        #expect(session.store.workspaces.map(\.jid) == ["web:home"])
        #expect(Set(session.store.sessionsByWorkspace["web:home"]?.map(\.id) ?? []) == ["s1", "s2"])
        #expect(session.store.selectedSessionId == "s1")
        #expect(session.store.messagesBySessionKey[key1]?.map(\.content) == ["Offline prompt", "Offline answer"])
        #expect(session.observedSessions.count == 2)

        // Verify D10 LocalStoreReader.AsyncValueObservation reacts to an EventRouter write.
        let msgStream = try #require(session.observeMessages(sessionKey: key1))
        var iterator = msgStream.makeAsyncIterator()
        let firstObserved = try await iterator.next()
        #expect(firstObserved?.map(\.id) == ["m1", "m2"])

        try await session.activeEventRouter.commitMessagesPage(
            sessionKey: key1,
            messages: [
                ChatMessage(id: "m3", chatJid: key1, sender: "assistant", senderName: "HappyClaw", content: "Observed live", timestamp: "2026-12-09T08:02:00Z", isFromMe: true, ingestSequence: 3),
            ]
        )
        let nextObserved = try await iterator.next()
        #expect(nextObserved?.map(\.id) == ["m1", "m2", "m3"])

        await env.closeCurrentSession(reason: .cancelled)?.value
    }
}
