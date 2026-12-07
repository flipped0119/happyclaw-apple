import Foundation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

private struct IsolationTestCredentials: CredentialStoring {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@Suite("Account state isolation", .serialized)
@MainActor
struct AccountStateIsolationTests {
    private func makeStore(environment: AppEnvironment? = nil) throws -> (store: AppStore, defaults: UserDefaults, suite: String) {
        let suite = "account-isolation-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let store = AppStore(
            keychain: IsolationTestCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false,
            environment: environment
        )
        return (store, defaults, suite)
    }

    @Test func appEnvironmentHoldsOnlyAllowlistedProcessWideState() {
        let allowlist: Set<String> = [
            "appearance", "hapticsEnabled", "voicePreferences", "liveActivitiesEnabled", "currentSession",
            "makeOwner",
        ]
        let labels = Set(Mirror(reflecting: AppEnvironment()).children.compactMap { child -> String? in
            guard let label = child.label, label != "_$observationRegistrar" else { return nil }
            return label.hasPrefix("_") ? String(label.dropFirst()) : label
        })
        #expect(
            labels == allowlist,
            "AppEnvironment stored properties changed: \(labels.sorted()). New process-wide state must be justified; account data belongs in HCAccountData."
        )
    }

    @Test func windowStoresShareTheOwnersEnvironmentAndSession() throws {
        let (owner, defaults, suite) = try makeStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let window = owner.makeWindowStore()
        #expect(window.environment === owner.environment)
        #expect(window.session === owner.session)
        #expect(owner.session === owner.environment.currentSession)
        #expect(owner.session.owner === owner)
        #expect(window.sharedData === owner.sharedData)
    }

    @Test func ownerStoreUsesTheInjectedEnvironment() throws {
        let environment = AppEnvironment()
        let (owner, defaults, suite) = try makeStore(environment: environment)
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(owner.environment === environment)
        #expect(owner.session === environment.currentSession)
        #expect(environment.currentSession.owner === owner)
    }

    @Test func accountTaskSetCancelsReplacedAndRemovedTasks() async {
        let tasks = AccountTaskSet()
        #expect(tasks.isEmpty)
        let first = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        tasks.set("a", first)
        #expect(!tasks.isEmpty)
        // Re-setting the same task must not cancel it.
        tasks.set("a", first)
        #expect(!first.isCancelled)

        let second = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        tasks.set("a", second)
        #expect(first.isCancelled)
        #expect(!second.isCancelled)

        tasks.cancel("a")
        #expect(second.isCancelled)
        #expect(tasks.isEmpty)

        let third = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        let fourth = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        tasks.set("b", third)
        tasks.set("c", fourth)
        tasks.set("c", nil)
        #expect(fourth.isCancelled)
        tasks.cancelAll()
        #expect(third.isCancelled)
        #expect(tasks.isEmpty)
    }
}

extension AppStore {
    /// The owner store of the session that is current now. Sign-in, sign-out, an expired login and
    /// demo mode replace the session, so assertions after them target the replacement's owner.
    var currentOwner: AppStore {
        guard let owner = environment.currentSession.owner else {
            Issue.record("The current session has no owner store")
            return self
        }
        return owner
    }

    /// Enters demo mode and returns the owner store of the demo session.
    func enteringDemoMode() -> AppStore {
        enterDemoMode()
        return currentOwner
    }
}

// MARK: - Session replacement

/// Records every request (method, path, bearer token) and every keychain write, in order.
private final class SessionEventLog: @unchecked Sendable {
    static let shared = SessionEventLog()
    private let lock = NSLock()
    private var entries: [String] = []
    func record(_ entry: String) { lock.withLock { entries.append(entry) } }
    var events: [String] { lock.withLock { entries } }
    func reset() { lock.withLock { entries = [] } }
}

private final class SessionURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) async -> (Int, String))?
    private var loadingTask: Task<Void, Never>?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let req = request, handler = Self.handler
        let token = req.value(forHTTPHeaderField: "Authorization").map { String($0.dropFirst("Bearer ".count)) } ?? "-"
        SessionEventLog.shared.record("\(req.httpMethod ?? "GET") \(req.url?.path ?? "") \(token)")
        loadingTask = Task { @Sendable [self] in
            let (status, body) = await handler?(req) ?? (200, "{}")
            guard !Task.isCancelled else { return }
            let response = HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: nil,
                                           headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { loadingTask?.cancel() }
}

private final class RecordingCredentials: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerCredentials?
    /// Runs on the main actor at the moment credentials are written.
    var onSave: (@MainActor () -> Void)?
    init(_ credentials: ServerCredentials? = nil) { stored = credentials }
    func save(_ credentials: ServerCredentials) throws {
        let callback = onSave
        MainActor.assumeIsolated { callback?() }
        lock.withLock { stored = credentials }
        SessionEventLog.shared.record("keychain.save \(credentials.sessionToken)")
    }
    func load() -> ServerCredentials? { lock.withLock { stored } }
    func clear() {
        lock.withLock { stored = nil }
        SessionEventLog.shared.record("keychain.clear")
    }
}

@MainActor
private final class Probe<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}

private let sessionServer = "https://session.example.com"
private let groupsBody = #"{"groups":{"web:w":{"name":"W","folder":"w","work_mode":"multi"}}}"#

private func loginBody(_ username: String, token: String) -> String {
    #"{"success":true,"session_token":"\#(token)","user":{"id":"\#(username)","username":"\#(username)","role":"admin","status":"active"}}"#
}

extension AccountStateIsolationTests {
    private func makeLiveStore(keychain: RecordingCredentials) throws -> (store: AppStore, cleanup: () -> Void) {
        let suite = "account-session-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("account-session-\(UUID().uuidString)")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SessionURLProtocol.self]
        config.urlCache = URLCache(memoryCapacity: 1 << 20, diskCapacity: 0)
        SessionEventLog.shared.reset()
        let store = AppStore(
            keychain: keychain, userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: URLSession(configuration: config),
            stateCacheDirectory: root.appendingPathComponent("cache"), outboxDirectory: root.appendingPathComponent("outbox"),
            autoRestore: false, enableWebSocket: false
        )
        return (store, {
            SessionURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        })
    }

    private func connect(_ store: AppStore, as username: String, token: String) {
        store.serverURLString = sessionServer
        store.activateIdentity(serverURL: sessionServer, username: username)
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: sessionServer)!, sessionToken: token,
                                             session: store.urlSession, enableResponseCache: false)
        store.currentUser = UserPublic(id: username, username: username)
        store.connectionState = .connected(demo: false)
        store.workspaces = [WorkspaceGroup(jid: "web:w", name: "W", folder: "w", workMode: "multi")]
    }

    // R0 1.2
    @Test func routeParkedWhileSignedOutWaitsForSignInButNeverCrossesIdentities() async throws {
        let (store, cleanup) = try makeLiveStore(keychain: RecordingCredentials())
        defer { cleanup() }
        let suite = "account-session-lock-\(UUID().uuidString)"
        let lockDefaults = try #require(UserDefaults(suiteName: suite))
        defer { lockDefaults.removePersistentDomain(forName: suite) }
        let appLock = AppLockCoordinator(userDefaults: lockDefaults, authenticator: { _ in .succeeded })
        func serve(_ user: String) {
            SessionURLProtocol.handler = { req in
                switch req.url?.path {
                case "/api/auth/login": (200, loginBody(user, token: "\(user).tok"))
                case "/api/groups": (200, groupsBody)
                default: (200, "{}")
                }
            }
        }
        serve("alice")

        // Parked while signed out: carried into the signed-in session and performed there.
        #expect(await store.performSystemRoute(.tab(.automations), appLock: appLock) == false)
        #expect(store.pendingSystemRoute == .tab(.automations))
        await store.signIn(serverURL: sessionServer, username: "alice", password: "pw")
        let alice = store.currentOwner
        #expect(alice !== store && alice.currentUser?.username == "alice")
        #expect(alice.pendingSystemRoute == .tab(.automations))
        await alice.consumePendingSystemRoute(appLock: appLock)
        #expect(alice.pendingSystemRoute == nil)
        #expect(alice.selectedTab == .automations)

        // Parked under alice: dropped when bob signs in.
        alice.pendingSystemRoute = .tab(.agents)
        serve("bob")
        await alice.signIn(serverURL: sessionServer, username: "bob", password: "pw")
        let bob = alice.currentOwner
        #expect(bob !== alice && bob.currentUser?.username == "bob")
        #expect(bob.pendingSystemRoute == nil)
    }

    // R0 1.5
    @Test func expiredLoginKeepsOutboxDraftsAndReadingPositionsForTheSameAccount() async throws {
        let keychain = RecordingCredentials(ServerCredentials(serverURL: sessionServer, username: "alice", sessionToken: "old.tok"))
        let (store, cleanup) = try makeLiveStore(keychain: keychain)
        defer { cleanup() }
        connect(store, as: "alice", token: "old.tok")
        store.selectedWorkspaceJid = "web:w"
        store.selectedSessionId = "s"
        let key = try #require(store.activeSessionKey)
        store.composerText = "未发送的草稿"
        store.rememberReadAnchor("m-1", for: key)
        let pending = PendingOutgoingMessage(id: "p1", sessionKey: key, content: "待发", attachments: [], mode: .queue,
                                             timestamp: "2026-12-06T10:15:00Z", isSending: false)
        store.pendingOutgoing = [pending.id: pending]
        #expect(store.persistPendingOutbox())
        SessionURLProtocol.handler = { _ in (401, #"{"error":"Unauthorized"}"#) }

        await store.loadWorkspaceWorkItems(workspaceJid: "web:w", force: true)
        let expired = store.currentOwner
        #expect(expired !== store && store.session.hasEnded)
        await expired.identityCleanupTask?.value
        #expect(keychain.load() == nil)
        #expect(expired.connectionState == .signedOut)
        #expect(expired.authError == "登录已失效，请重新登录。")

        // The same account signs in again: everything it left behind is still there.
        expired.activateIdentity(serverURL: sessionServer, username: "alice")
        expired.loadPersistedOutbox()
        #expect(expired.pendingOutgoing[pending.id]?.content == "待发")
        #expect(expired.lastReadAnchorBySessionKey[key]?.messageId == "m-1")
        #expect(expired.draftsBySessionKey[expired.draftKey(key)]?.text == "未发送的草稿")
    }

    // R0 1.9
    @Test func signInEndsTheOldSessionBeforeSavingCredentialsAndRevokesItWithTheOldClient() async throws {
        let keychain = RecordingCredentials(ServerCredentials(serverURL: sessionServer, username: "alice", sessionToken: "old.tok"))
        let (store, cleanup) = try makeLiveStore(keychain: keychain)
        defer { cleanup() }
        connect(store, as: "alice", token: "old.tok")
        store.registeredAPNsToken = "aabbcc"
        let old = store.session, environment = store.environment
        let atSave = Probe<(ended: Bool, replaced: Bool, newOwnerSignedIn: Bool)?>(nil)
        keychain.onSave = {
            atSave.value = (old.hasEnded, environment.currentSession !== old, environment.currentSession.owner?.currentUser != nil)
        }
        SessionURLProtocol.handler = { req in
            switch req.url?.path {
            case "/api/auth/login": (200, loginBody("bob", token: "new.tok"))
            case "/api/groups": (200, groupsBody)
            default: (200, "{}")
            }
        }

        await store.signIn(serverURL: sessionServer, username: "bob", password: "pw")
        let live = store.currentOwner
        #expect(live !== store && live.currentUser?.username == "bob")
        #expect(live.connectionState == .connected(demo: false))
        #expect(keychain.load()?.sessionToken == "new.tok")
        // At the keychain write the old session had already ended and been replaced, and the new
        // owner had not taken on the new identity yet.
        let state = try #require(atSave.value)
        #expect(state.ended && state.replaced && !state.newOwnerSignedIn)

        let events = SessionEventLog.shared.events
        let save = try #require(events.firstIndex(of: "keychain.save new.tok"))
        let unregister = try #require(events.firstIndex(of: "POST /api/push/apns/unregister old.tok"))
        let logout = try #require(events.firstIndex(of: "POST /api/auth/logout old.tok"))
        let firstNew = try #require(events.firstIndex { $0.hasSuffix(" new.tok") && !$0.hasPrefix("keychain") })
        // The old client unregisters APNs and logs out; the new session's requests wait for that cleanup.
        #expect(save < firstNew)
        #expect(unregister < logout && logout < firstNew)
        #expect(!events.contains { $0.hasPrefix("POST /api/push/apns/unregister new.tok") || $0 == "POST /api/auth/logout new.tok" })
    }

    // R0 6.1
    @Test func coldStartRestoreEndsNoSessionAndKeepsTheURLCache() async throws {
        let keychain = RecordingCredentials(ServerCredentials(serverURL: sessionServer, username: "alice", sessionToken: "tok"))
        let (store, cleanup) = try makeLiveStore(keychain: keychain)
        defer { cleanup() }
        let environment = store.environment
        let session = environment.currentSession
        let built = Probe(0)
        let makeOwner = try #require(environment.makeOwner)
        environment.makeOwner = { built.value += 1; return makeOwner($0) }
        let cache = try #require(store.urlSession.configuration.urlCache)
        let cachedURL = try #require(URL(string: "\(sessionServer)/media/a.png"))
        let cachedRequest = URLRequest(url: cachedURL)
        let cachedResponse = try #require(HTTPURLResponse(url: cachedURL, statusCode: 200, httpVersion: nil,
                                                          headerFields: ["Cache-Control": "max-age=3600"]))
        cache.storeCachedResponse(CachedURLResponse(response: cachedResponse, data: Data([1, 2, 3])), for: cachedRequest)
        #expect(cache.cachedResponse(for: cachedRequest) != nil)
        SessionURLProtocol.handler = { req in
            switch req.url?.path {
            case "/api/auth/me": (200, #"{"user":{"id":"alice","username":"alice","role":"admin","status":"active"}}"#)
            case "/api/groups": (200, groupsBody)
            default: (200, "{}")
            }
        }

        await store.restoreSavedSessionNow()
        #expect(store.connectionState == .connected(demo: false))
        #expect(store.currentUser?.username == "alice")
        #expect(environment.currentSession === session && environment.currentSession.id == session.id)
        #expect(!session.hasEnded && session.owner === store)
        #expect(built.value == 0)
        #expect(cache.cachedResponse(for: cachedRequest) != nil)
        #expect(keychain.load()?.sessionToken == "tok")
        let events = SessionEventLog.shared.events
        #expect(!events.contains("keychain.clear"))
        #expect(!events.contains { $0.contains("/api/auth/logout") || $0.contains("/apns/unregister") })
    }

    @Test func lateWritesFromAnEndedSessionNeverReachItsReplacement() async throws {
        let (store, cleanup) = try makeLiveStore(keychain: RecordingCredentials())
        defer { cleanup() }
        connect(store, as: "alice", token: "old.tok")
        let window = store.makeWindowStore()
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        SessionURLProtocol.handler = { req in
            guard req.url?.path.hasSuffix("/work-items") == true else { return (200, "{}") }
            started.continuation.yield(())
            for await _ in release.stream { break }
            return (200, #"{"items":[{"id":"wi-late","title":"迟到","status":"open","workspace_jid":"web:w"}]}"#)
        }

        let late = Task { await store.loadWorkspaceWorkItems(workspaceJid: "web:w", force: true) }
        for await _ in started.stream { break }
        await store.signOut()
        let next = store.currentOwner
        release.continuation.yield(())
        await late.value
        // Writes through the ended stores land in the ended session's data only.
        store.workspaces.append(WorkspaceGroup(jid: "web:late", name: "Late", folder: "late"))
        store.currentUser = UserPublic(id: "alice", username: "alice")
        store.workspaceWorkItemsByJid["web:w"] = []
        window.selectedWorkspaceJid = "web:late"
        window.composerText = "迟到的草稿"

        #expect(next !== store && store.environment.currentSession === next.session)
        let scene = next.makeWindowStore()
        for replacement in [next, scene] {
            #expect(replacement.connectionState == .signedOut && replacement.currentUser == nil)
            #expect(replacement.workspaces.isEmpty && replacement.workspaceWorkItemsByJid.isEmpty)
            #expect(replacement.selectedWorkspaceJid == nil && replacement.composerText.isEmpty)
        }
    }
}
