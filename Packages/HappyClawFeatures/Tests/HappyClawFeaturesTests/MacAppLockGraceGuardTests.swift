import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import os
import Testing
@testable import HappyClawFeatures

enum GraceInterruptReply: CaseIterable, Sendable { case interrupted, idle, failure }

private final class GraceURLProtocol: URLProtocol, @unchecked Sendable {
    struct PendingWrite: @unchecked Sendable {
        let method: String?
        let path: String?
        let respond: () -> Void
    }

    static let requests = OSAllocatedUnfairLock(initialState: [String]())
    static let pendingWrite = OSAllocatedUnfairLock<AsyncStream<PendingWrite>.Continuation?>(initialState: nil)
    static let pendingRead = OSAllocatedUnfairLock<AsyncStream<PendingWrite>.Continuation?>(initialState: nil)
    static let interruptReply = OSAllocatedUnfairLock(initialState: GraceInterruptReply.interrupted)
    static var paths: [String] { requests.withLock { $0 } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        Self.requests.withLock { $0.append(request.url?.path ?? "") }
        let queue = request.httpMethod == "GET" ? Self.pendingRead : Self.pendingWrite
        let gate = queue.withLock { pending in
            defer { pending = nil }
            return pending
        }
        if let gate {
            let pending = PendingWrite(method: request.httpMethod, path: request.url?.path, respond: { self.respond() })
            gate.yield(pending)
            return
        }
        respond()
    }

    func respond() {
        let reply = Self.interruptReply.withLock { $0 }
        let status = request.url?.lastPathComponent == "interrupt" && reply == .failure ? 400 : 200
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let body: String
        switch url.lastPathComponent {
        case "interrupt":
            body = reply == .idle ? #"{"success":true,"interrupted":false}"# : #"{"success":true,"interrupted":true}"#
        case "messages": body = #"{"messages":[],"hasMore":false}"#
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

    /// Pause only the first matching request. Finish the stream even if the action exits
    /// without making a request, so a regression fails the assertion instead of hanging.
    private func withSuspendedResponse<Value: Sendable>(
        read: Bool, start: @MainActor () -> Task<Value, Never>,
        beforeResponse: @MainActor (GraceURLProtocol.PendingWrite) -> Void
    ) async -> Value {
        let gate = AsyncStream<GraceURLProtocol.PendingWrite>.makeStream()
        let queue = read ? GraceURLProtocol.pendingRead : GraceURLProtocol.pendingWrite
        queue.withLock { $0 = gate.continuation }
        defer { queue.withLock { $0 = nil } }
        let task = start()
        let completion = Task {
            defer { gate.continuation.finish() }
            return await task.value
        }
        var received = false
        for await pending in gate.stream {
            queue.withLock { $0 = nil }
            received = true
            beforeResponse(pending)
            pending.respond()
            break
        }
        #expect(received)
        return await completion.value
    }

    @Test(arguments: GraceInterruptReply.allCases)
    func lockedInterruptResponseOnlyClearsStoppingMarker(_ reply: GraceInterruptReply) async throws {
        try await withMenu { store, lock, _, _ in
            let key = SessionAddress.runtimeJid(workspaceJid: "home", sessionId: "running")
            var reducer = StreamTurnReducer()
            reducer.start()
            reducer.apply(StreamEventPayload(eventType: "text_delta", text: "pending"))
            store.reducerBySessionKey[key] = reducer
            store.runnerStates[key] = "running"
            store.chatError = "unchanged"
            GraceURLProtocol.interruptReply.withLock { $0 = reply }
            defer { GraceURLProtocol.interruptReply.withLock { $0 = .interrupted } }
            let interrupted = await withSuspendedResponse(read: false) {
                Task { await store.interruptSession(workspaceJid: "home", sessionId: "running") }
            } beforeResponse: { pending in
                #expect(pending.method == "POST")
                #expect(pending.path?.hasSuffix("/interrupt") == true)
                #expect(store.stoppingSessionKeys.contains(key))
                lock.lockIfEnabled()
            }
            #expect(!interrupted)
            #expect(!store.stoppingSessionKeys.contains(key))
            #expect(store.interruptFallbackTasks[key] == nil)
            #expect(store.runnerStates[key] == "running")
            #expect(store.reducerBySessionKey[key] == reducer)
            #expect(store.chatError == "unchanged")
            #expect(store.platformToast == nil)
            #expect(GraceURLProtocol.paths.count == 1)
        }
    }

    @Test func lockedFallbackClearsMarkerWithoutReconcilingOrFetching() async throws {
        try await withMenu { store, lock, _, _ in
            let key = SessionAddress.runtimeJid(workspaceJid: "home", sessionId: "running")
            var reducer = StreamTurnReducer()
            reducer.start()
            reducer.apply(StreamEventPayload(eventType: "text_delta", text: "pending"))
            reducer.apply(StreamEventPayload(eventType: "status", statusText: "interrupted"))
            try #require(reducer.isInterrupted)
            store.reducerBySessionKey[key] = reducer
            store.stoppingSessionKeys.insert(key)
            store.scheduleInterruptFallback(for: key, delay: .zero)
            let fallback = try #require(store.interruptFallbackTasks[key])
            lock.lockIfEnabled()
            await fallback.value
            #expect(!store.stoppingSessionKeys.contains(key))
            #expect(store.interruptFallbackTasks[key] == nil)
            #expect(store.reducerBySessionKey[key] == reducer)
            #expect(store.messagesBySessionKey[key] == nil)
            #expect(GraceURLProtocol.paths.isEmpty)
        }
    }

    @Test func lockDuringFallbackFetchDiscardsMessagePage() async throws {
        try await withMenu { store, lock, _, _ in
            let key = SessionAddress.runtimeJid(workspaceJid: "home", sessionId: "running")
            store.hasMoreMessagesBySessionKey[key] = true
            store.stoppingSessionKeys.insert(key)
            await withSuspendedResponse(read: true) {
                store.scheduleInterruptFallback(for: key, delay: .zero)
                let fallback = store.interruptFallbackTasks[key]
                return Task<Void, Never> { if let fallback { await fallback.value } }
            } beforeResponse: { pending in
                #expect(pending.path == "/api/groups/home/messages")
                lock.lockIfEnabled()
            }
            #expect(store.hasMoreMessagesBySessionKey[key] == true)
            #expect(!store.stoppingSessionKeys.contains(key))
            #expect(GraceURLProtocol.paths.count == 1)
        }
    }

    @Test(arguments: [true, false])
    func externalRefreshDiscardsLockedResponse(windowCommand: Bool) async throws {
        try await withMenu { store, lock, menu, _ in
            store.workspaces = [WorkspaceGroup(jid: "home", name: "Home", folder: "home")]
            store.chatError = "unchanged"
            await withSuspendedResponse(read: true) {
                if windowCommand {
                    return WindowCommandActionDispatcher.runAsync(store: store) { await store.refreshWorkspaces() }
                }
                return Task { await menu.perform(.refresh) {} }
            } beforeResponse: { pending in
                #expect(pending.method == "GET")
                #expect(pending.path == "/api/groups")
                lock.lockIfEnabled()
            }
            #expect(store.workspaces.map(\.jid) == ["home"])
            #expect(store.selectedSessionId == "running")
            #expect(store.chatError == "unchanged")
            #expect(!store.isLoadingSessions)
            #expect(GraceURLProtocol.paths == ["/api/groups"])
        }
    }

    @Test func guardedSessionRefreshDiscardsLockedResponseButBackgroundSyncRemainsAvailable() async throws {
        try await withMenu { store, lock, _, _ in
            await withSuspendedResponse(read: true) {
                Task { await store.renameSession(workspaceJid: "home", sessionId: "running", name: "New") }
            } beforeResponse: { pending in
                #expect(pending.path == "/api/groups/home/agents")
                lock.lockIfEnabled()
            }
            #expect(store.sessionsByWorkspace["home"] == nil)
            #expect(store.platformToast == nil)
            #expect(!AppLockActionGate.enforcesExternalContinuationLock)
            await store.refreshSessions(workspaceJid: "home")
            #expect(store.sessionsByWorkspace["home"]?.first?.id == "created")
        }
    }

    @Test func staleSyncCommandCannotChangeTab() async throws {
        try await withMenu { store, lock, _, advance in
            advance(60)
            #expect(!lock.isLocked)
            WindowCommandActionDispatcher.runSync(store: store) { store.selectedTab = .agents }
            #expect(lock.isLocked)
            #expect(store.selectedTab == .chat)
            #expect(GraceURLProtocol.paths.isEmpty)
        }
    }

    @Test func queuedCommandChecksGraceInsideTask() async throws {
        try await withMenu { store, lock, _, advance in
            let task = WindowCommandActionDispatcher.runAsync(store: store) {
                store.selectedTab = .agents
                await store.refreshWorkspaces()
            }
            advance(60)
            #expect(!lock.isLocked)
            await task.value
            #expect(lock.isLocked)
            #expect(store.selectedTab == .chat)
            #expect(GraceURLProtocol.paths.isEmpty)
        }
    }

    @Test(arguments: [true, false])
    func commandsWithinGraceAndAfterUnlock(expireFirst: Bool) async throws {
        try await withMenu { store, lock, _, advance in
            advance(expireFirst ? 60 : 59)
            if expireFirst {
                try #require(lock.refreshForExternalEntry())
                await lock.unlock()
            }
            WindowCommandActionDispatcher.runSync(store: store) { store.selectedTab = .agents }
            #expect(store.selectedTab == .agents)
            let command = WindowCommandActionDispatcher.runAsync(store: store) {
                #expect(AppLockActionGate.enforcesExternalContinuationLock)
                await store.refreshWorkspaces()
            }
            await command.value
            #expect(!lock.isLocked)
            #expect(GraceURLProtocol.paths.contains("/api/groups"))
            #expect(!AppLockActionGate.enforcesExternalContinuationLock)
        }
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
