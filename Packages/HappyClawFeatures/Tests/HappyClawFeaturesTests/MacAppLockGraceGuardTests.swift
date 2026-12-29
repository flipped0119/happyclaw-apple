import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import os
import Testing
@testable import HappyClawFeatures

private final class GraceURLProtocol: URLProtocol, @unchecked Sendable {
    struct PendingWrite: @unchecked Sendable {
        let method: String?
        let path: String?
        let respond: () -> Void
    }

    static let requests = OSAllocatedUnfairLock(initialState: [String]())
    static let pendingWrite = OSAllocatedUnfairLock<AsyncStream<PendingWrite>.Continuation?>(initialState: nil)
    static var paths: [String] { requests.withLock { $0 } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.requests.withLock { $0.append(request.url?.path ?? "") }
        if request.httpMethod != "GET", let gate = Self.pendingWrite.withLock({ $0 }) {
            let pending = PendingWrite(method: request.httpMethod, path: request.url?.path, respond: { self.respond() })
            gate.yield(pending)
            return
        }
        respond()
    }

    func respond() {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let body: String
        switch url.lastPathComponent {
        case "interrupt": body = #"{"success":true,"interrupted":true}"#
        case "groups": body = #"{"groups":{},"sessions_by_group":{}}"#
        case "sessions" where request.httpMethod == "POST":
            body = #"{"session":{"id":"created","name":"Created"}}"#
        case "sessions", "agents": body = #"{"sessions":[{"id":"created","name":"Created"}]}"#
        default: body = #"{"files":[]}"#
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MacAppLockGraceGuardTests {
    private func withMenu(
        _ test: @MainActor (AppStore, AppLockCoordinator, MacMenuBarActionController, (Int) -> Void) async throws -> Void
    ) async throws {
        GraceURLProtocol.requests.withLock { $0.removeAll() }
        let defaults = try #require(TestDefaults.suite(named: "menu-lock-\(UUID())"))
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GraceURLProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let store = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: session, autoRestore: false, enableWebSocket: false, persistsSessionState: false
        )
        store.connectionState = .connected(demo: false)
        store.apiClient = store.makeAPIClient(baseURL: try #require(URL(string: "https://menu.example.com")),
                                              sessionToken: "test")
        store.selectedWorkspaceJid = "home"
        store.selectedSessionId = "running"
        let instant = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
        let ready = AsyncStream<Void>.makeStream()
        let wake = AsyncStream<Void>.makeStream()
        defer { ready.continuation.finish(); wake.continuation.finish() }
        let lock = AppLockCoordinator(
            userDefaults: defaults, authenticator: { _ in .succeeded }, now: { instant.withLock { $0 } },
            graceWait: { _ in
                ready.continuation.yield(())
                for await _ in wake.stream { break }
            }
        )
        let token = AppLockSecurityBridge.attach(store: store, appLock: lock, extensionStoreProvider: { nil })
        try #require(await lock.setEnabled(true))
        try #require(await lock.setLockDelay(.oneMinute))
        let scene = UUID()
        lock.sceneDidChangePhase(scene, to: .active)
        let menu = MacMenuBarActionController(store: store)
        lock.sceneDidDisconnect(scene)
        // Hold the timer so the very first action must settle the stale snapshot.
        for await _ in ready.stream { break }
        try await test(store, lock, menu) { seconds in
            instant.withLock { $0 = $0.advanced(by: .seconds(seconds)) }
        }
        lock.removeSecurityBridgeObserver(token)
        #expect(AppLockSecurityBridge.attachedCoordinator(for: store) == nil)
    }

    @Test func explicitAndEnvironmentLocksPrecedeStoreAttachment() throws {
        let defaults = try #require(TestDefaults.suite(named: "menu-resolution-\(UUID())"))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let environment = AppEnvironment(
            keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            transports: HappyClawTransports(http: StubHTTPTransport(), events: URLSessionEventTransport(), persistsState: false),
            autoRestore: false, enableWebSocket: false, registerAsActive: false, wireSystemServices: false
        )
        let store = environment.activeStore
        let attached = AppLockCoordinator(userDefaults: defaults)
        let registered = AppLockCoordinator(userDefaults: defaults)
        let explicit = AppLockCoordinator(userDefaults: defaults)
        let token = AppLockSecurityBridge.attach(store: store, appLock: attached, extensionStoreProvider: { nil })
        environment.installAppLockSecurityBridge(appLock: registered, extensionStoreProvider: { nil })
        #expect(AppLockActionGate.coordinator(for: store, appLock: explicit) === explicit)
        #expect(AppLockActionGate.coordinator(for: store) === registered)
        environment.uninstallAppLockSecurityBridge()
        #expect(AppLockActionGate.coordinator(for: store) === attached)
        attached.removeStateChangeObserver(token)
        #expect(AppLockSecurityBridge.attachedCoordinator(for: store) == nil)
    }

    @Test(arguments: [MacMenuBarActionController.Action.create, .interrupt("home", "running"), .switchWorkspace("other"), .refresh])
    func staleMenuActionCannotActivateOrMutate(_ action: MacMenuBarActionController.Action) async throws {
        try await withMenu { store, lock, menu, advance in
            advance(60)
            #expect(!lock.isLocked)
            var opened = false
            await menu.perform(action) { opened = true }
            #expect(lock.isLocked)
            #expect(!opened)
            #expect(store.selectedWorkspaceJid == "home")
            #expect(store.selectedSessionId == "running")
            #expect(!store.isSessionStopping(workspaceJid: "home", sessionId: "running"))
            #expect(!store.isCreatingSession)
            #expect(GraceURLProtocol.paths.isEmpty)
        }
    }

    @Test(arguments: [true, false], [true, false])
    func directActionsCheckBeforeBusyStateOrNetwork(alreadyLocked: Bool, createFirst: Bool) async throws {
        try await withMenu { store, lock, _, advance in
            store.chatError = "unchanged"
            if alreadyLocked { lock.lockIfEnabled() } else { advance(61) }
            #expect(lock.isLocked == alreadyLocked)
            if createFirst {
                #expect(await store.createSession(in: "home") == nil)
            } else {
                #expect(await store.interruptSession(workspaceJid: "home", sessionId: "running") == false)
            }
            #expect(lock.isLocked)
            #expect(await store.createSession(in: "home") == nil)
            #expect(await store.interruptSession(workspaceJid: "home", sessionId: "running") == false)
            await store.renameWorkspace(jid: "home", name: "Blocked")
            await store.renameSession(workspaceJid: "home", sessionId: "running", name: "Blocked")
            await store.deleteSession(workspaceJid: "home", sessionId: "running")
            #expect(store.chatError == "unchanged")
            #expect(!store.isCreatingSession)
            #expect(!store.isSessionStopping(workspaceJid: "home", sessionId: "running"))
            #expect(GraceURLProtocol.paths.isEmpty)
        }
    }

    enum Mutation: Sendable { case create, renameWorkspace, renameSession, deleteSession }

    @Test(arguments: [Mutation.create, .renameWorkspace, .renameSession, .deleteSession])
    func lockDuringWriteBlocksSelectionAndFollowUps(_ mutation: Mutation) async throws {
        try await withMenu { store, lock, _, _ in
            store.composerText = "unsent draft"
            let gate = AsyncStream<GraceURLProtocol.PendingWrite>.makeStream()
            GraceURLProtocol.pendingWrite.withLock { $0 = gate.continuation }
            defer {
                GraceURLProtocol.pendingWrite.withLock { $0 = nil }
                gate.continuation.finish()
            }
            let write = Task<SessionInfo?, Never> { @MainActor in
                defer { gate.continuation.finish() }
                switch mutation {
                case .create: return await store.createSession(in: "home")
                case .renameWorkspace: await store.renameWorkspace(jid: "home", name: "New")
                case .renameSession: await store.renameSession(workspaceJid: "home", sessionId: "running", name: "New")
                case .deleteSession: await store.deleteSession(workspaceJid: "home", sessionId: "running")
                }
                return nil
            }
            for await pending in gate.stream {
                GraceURLProtocol.pendingWrite.withLock { $0 = nil }
                if case .create = mutation {
                    #expect(pending.method == "POST")
                    #expect(pending.path == "/api/groups/home/sessions")
                    #expect(store.isCreatingSession)
                }
                lock.lockIfEnabled()
                pending.respond()
                break
            }
            let result = await write.value
            #expect(result == nil)
            #expect(lock.isLocked)
            #expect(store.selectedWorkspaceJid == "home")
            #expect(store.selectedSessionId == "running")
            #expect(store.composerText == "unsent draft")
            #expect(!store.isCreatingSession)
            #expect(GraceURLProtocol.paths.count == 1)
        }
    }

    @Test(arguments: [true, false])
    func actionsWorkWithinGraceAndAfterUnlock(expireFirst: Bool) async throws {
        try await withMenu { store, lock, menu, advance in
            advance(expireFirst ? 60 : 59)
            if expireFirst {
                try #require(lock.refreshForExternalEntry())
                await lock.unlock()
            }
            try #require(!lock.isLocked)
            var opens = 0
            await menu.perform(.switchWorkspace("other")) { opens += 1 }
            #expect(store.selectedWorkspaceJid == "other")
            await menu.perform(.create) { opens += 1 }
            #expect(store.selectedSessionId == "created")
            #expect(opens == 2)
            await menu.perform(.interrupt("other", "created")) { opens += 1 }
            #expect(store.isSessionStopping(workspaceJid: "other", sessionId: "created"))
            #expect(await store.interruptSession(workspaceJid: "home", sessionId: "running"))
            let direct = await store.createSession(in: "home")
            #expect(direct?.id == "created")
            await menu.perform(.refresh) { opens += 1 }
            #expect(GraceURLProtocol.paths.contains("/api/groups"))
            #expect(GraceURLProtocol.paths.filter { $0.hasSuffix("/interrupt") }.count == 2)
            #expect(opens == 2)
            #expect(!lock.isLocked)
        }
    }
}
