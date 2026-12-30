import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import os
import Testing
@testable import HappyClawFeatures

enum GraceInterruptReply: CaseIterable, Sendable { case interrupted, idle, failure }

private final class GraceHTTPTransport: HTTPTransport, @unchecked Sendable {
    struct PendingWrite: @unchecked Sendable {
        let method: String?
        let path: String?
        let respond: @Sendable () -> Void
    }

    enum Fixture: Sendable { case standard, paged, savedSession, pinSuccess, pinFailure, modelFailure }
    static let fixture = OSAllocatedUnfairLock(initialState: Fixture.standard)
    static let requests = OSAllocatedUnfairLock(initialState: [String]())
    static let pendingWrite = OSAllocatedUnfairLock<AsyncStream<PendingWrite>.Continuation?>(initialState: nil)
    static let pendingRead = OSAllocatedUnfairLock<AsyncStream<PendingWrite>.Continuation?>(initialState: nil)
    static let interruptReply = OSAllocatedUnfairLock(initialState: GraceInterruptReply.interrupted)
    static var paths: [String] { requests.withLock { $0 } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        Self.requests.withLock { $0.append(request.url?.path ?? "") }
        // The saved-selection test pauses the backfill, not the initial workspace list.
        if request.url?.lastPathComponent == "groups", Self.fixture.withLock({ $0 == .savedSession }) {
            return try Self.buildResponse(for: request)
        }
        let queue = request.httpMethod == "GET" ? Self.pendingRead : Self.pendingWrite
        let gate = queue.withLock { pending in
            defer { pending = nil }
            return pending
        }
        if let gate {
            let release = AsyncStream<Void>.makeStream()
            let pending = PendingWrite(
                method: request.httpMethod,
                path: request.url?.path,
                respond: { release.continuation.finish() }
            )
            gate.yield(pending)
            for await _ in release.stream {}
            try Task.checkCancellation()
        }
        return try Self.buildResponse(for: request)
    }

    private static func buildResponse(for request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let reply = Self.interruptReply.withLock { $0 }
        let fixture = Self.fixture.withLock { $0 }
        let failed = (request.url?.lastPathComponent == "interrupt" && reply == .failure)
            || (request.httpMethod == "PATCH" && fixture == .pinFailure)
            || (request.url?.lastPathComponent == "model-selection" && fixture == .modelFailure)
        let status = failed ? 400 : 200
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil,
                                             headerFields: ["Content-Type": "application/json"]) else {
            throw URLError(.badURL)
        }
        let body: String
        switch url.lastPathComponent {
        case "groups" where fixture == .savedSession:
            body = #"""
            {"groups":{"home":{"name":"Home","folder":"home","is_my_home":true}},
             "sessions_by_group":{"home":[{"id":"first","name":"First"}]},
             "sessions_page_by_group":{"home":{"limit":1,"total":2,"hasMore":true}}}
            """#
        case "agents" where fixture == .paged || fixture == .savedSession:
            let offset = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "offset" }?.value
            body = offset == "1"
                ? #"{"sessions":[{"id":"saved","name":"Saved"}],"total":2,"hasMore":false}"#
                : #"{"sessions":[{"id":"first","name":"First"}],"total":2,"hasMore":true}"#
        case "running" where request.httpMethod == "PATCH" && fixture == .pinSuccess:
            body = #"{"success":true,"pinned_at":"2001-01-01T00:00:00Z"}"#
        case "running" where fixture == .pinFailure:
            body = #"{"error":"pin failed"}"#
        case "interrupt":
            body = reply == .idle ? #"{"success":true,"interrupted":false}"# : #"{"success":true,"interrupted":true}"#
        case "messages": body = #"{"messages":[],"hasMore":false}"#
        case "groups": body = #"{"groups":{},"sessions_by_group":{}}"#
        case "sessions" where request.httpMethod == "POST":
            body = #"{"session":{"id":"created","name":"Created"}}"#
        case "sessions", "agents": body = #"{"sessions":[{"id":"created","name":"Created"}]}"#
        default: body = #"{"files":[]}"#
        }
        return (Data(body.utf8), response)
    }
}

@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct MacAppLockGraceGuardTests {
    private func withMenu(
        _ test: @MainActor (AppStore, AppLockCoordinator, MacMenuBarActionController, (Int) -> Void) async throws -> Void
    ) async throws {
        GraceHTTPTransport.requests.withLock { $0.removeAll() }
        defer {
            GraceHTTPTransport.fixture.withLock { $0 = .standard }
            GraceHTTPTransport.pendingRead.withLock { $0 = nil }
            GraceHTTPTransport.pendingWrite.withLock { $0 = nil }
            GraceHTTPTransport.interruptReply.withLock { $0 = .interrupted }
        }
        let defaults = try #require(TestDefaults.suite(named: "menu-lock-\(UUID())"))
        let transport = GraceHTTPTransport()
        let store = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport, autoRestore: false, enableWebSocket: false, persistsSessionState: false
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
        beforeResponse: @MainActor (GraceHTTPTransport.PendingWrite) -> Void
    ) async -> Value {
        let gate = AsyncStream<GraceHTTPTransport.PendingWrite>.makeStream()
        let queue = read ? GraceHTTPTransport.pendingRead : GraceHTTPTransport.pendingWrite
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

    @Test func externalPagingStopsBeforeSecondRequest() async throws {
        try await withMenu { store, lock, _, advance in
            GraceHTTPTransport.fixture.withLock { $0 = .paged }
            await withSuspendedResponse(read: true) {
                WindowCommandActionDispatcher.runAsync(store: store) {
                    await store.refreshSessions(workspaceJid: "home")
                }
            } beforeResponse: { pending in
                #expect(pending.path == "/api/groups/home/agents")
                advance(60)
            }
            #expect(lock.isLocked)
            #expect(GraceHTTPTransport.paths == ["/api/groups/home/agents"])
            #expect(store.sessionsByWorkspace["home"] == nil)
            #expect(store.chatError == nil)

            // Same first page requires a second request for ordinary background sync.
            await store.refreshSessions(workspaceJid: "home")
            #expect(GraceHTTPTransport.paths.count == 3)
            #expect(store.sessionsByWorkspace["home"]?.count == 2)
        }
    }

    @Test(arguments: [true, false])
    func savedSessionBackfillStopsBeforeSelectionAndHydration(windowed: Bool) async throws {
        try await withMenu { standalone, lock, _, advance in
            GraceHTTPTransport.fixture.withLock { $0 = .savedSession }
            let defaults = standalone.userDefaults
            defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
            let environment = AppEnvironment(
                keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
                httpTransport: standalone.transports.http, autoRestore: false, enableWebSocket: false,
                registerAsActive: false, wireSystemServices: false
            )
            let store: AppStore
            let scene: SceneSession?
            if windowed {
                environment.appLockSecurityRegistration = AppLockSecurityBridge.attach(
                    environment: environment, appLock: lock, extensionStoreProvider: { nil }, publishSnapshot: { _, _ in }
                )
                store = environment.replaceSession(serverURL: "https://menu.example.com", username: "tester").next.store
                store.connectionState = .connected(demo: false)
                store.apiClient = standalone.apiClient
                scene = environment.makeSceneSession()
            } else {
                store = standalone
                scene = nil
            }
            defer { environment.uninstallAppLockSecurityBridge() }
            store.selectedWorkspaceJid = nil
            store.selectedSessionId = nil
            let workspaceKey = store.scopedDefaultsKey(AppStore.lastWorkspaceDefaultsKey)
            let sessionKey = store.scopedDefaultsKey(AppStore.lastSessionDefaultsKey)
            defaults.set("home", forKey: workspaceKey)
            defaults.set("saved", forKey: sessionKey)
            let menu = MacMenuBarActionController(store: store, scene: scene)
            await withSuspendedResponse(read: true) {
                Task { await menu.perform(.refresh) {} }
            } beforeResponse: { pending in
                #expect(pending.path == "/api/groups/home/agents")
                #expect(store.sessionsByWorkspace["home"]?.map(\.id) == ["first"])
                advance(60)
            }
            #expect(lock.isLocked)
            #expect(scene?.selectedWorkspaceJid == nil)
            #expect(scene?.selectedSessionId == nil)
            #expect(store.selectedWorkspaceJid == nil)
            #expect(store.selectedSessionId == nil)
            #expect(defaults.string(forKey: workspaceKey) == "home")
            #expect(defaults.string(forKey: sessionKey) == "saved")
            #expect(store.sessionsByWorkspace["home"]?.map(\.id) == ["first"])
            #expect(GraceHTTPTransport.paths == ["/api/groups", "/api/groups/home/agents"])
        }
    }

    @Test func lockedModelResponseDoesNotLaunchWorkspaceFallback() async throws {
        try await withMenu { store, lock, _, advance in
            GraceHTTPTransport.fixture.withLock { $0 = .modelFailure }
            await withSuspendedResponse(read: true) {
                WindowCommandActionDispatcher.runAsync(store: store) {
                    await store.loadActiveModelSelection(force: true, workspaceJid: "home", sessionId: "running")
                }
            } beforeResponse: { pending in
                #expect(pending.path == "/api/groups/home/model-selection")
                advance(60)
            }
            #expect(lock.isLocked)
            #expect(store.modelSelectionError == nil)
            #expect(GraceHTTPTransport.paths == ["/api/groups/home/model-selection"])
        }
    }

    @Test(arguments: [true, false])
    func lockedPinCompletionSuppressesUIAndOnlyRollsBackFailure(fails: Bool) async throws {
        try await withMenu { store, lock, _, advance in
            GraceHTTPTransport.fixture.withLock { $0 = fails ? .pinFailure : .pinSuccess }
            let session = SessionInfo(id: "running", name: "Private title", createdAt: "2026-01-01T00:00:00Z")
            let key = SessionAddress.runtimeJid(workspaceJid: "home", sessionId: session.id)
            store.sessionsByWorkspace["home"] = [session]
            var optimistic: SyncedSessionPin?
            await withSuspendedResponse(read: false) {
                WindowCommandActionDispatcher.runAsync(store: store) {
                    await store.togglePinSession(workspaceJid: "home", session: session)
                }
            } beforeResponse: { pending in
                #expect(pending.method == "PATCH")
                #expect(pending.path == "/api/groups/home/sessions/running")
                optimistic = store.pinnedSessionsByKey[key]
                #expect(optimistic?.pinned == true)
                advance(60)
            }
            #expect(lock.isLocked)
            #expect(store.platformToast == nil)
            #expect(store.chatError == nil)
            #expect(GraceHTTPTransport.paths.count == 1)
            if fails {
                #expect(store.sessionsByWorkspace["home"]?.first?.isPinned == false)
                #expect(store.pinnedSessionsByKey[key]?.pinned == false)
            } else {
                #expect(store.sessionsByWorkspace["home"]?.first?.pinnedAt == optimistic?.pinnedAt)
                #expect(store.pinnedSessionsByKey[key] == optimistic)
            }
        }
    }

    @Test(arguments: [true, false])
    func directPinRejectsLockedOrExpiredEntry(alreadyLocked: Bool) async throws {
        try await withMenu { store, lock, _, advance in
            let session = SessionInfo(id: "running", name: "Private title", createdAt: "2026-01-01T00:00:00Z")
            store.sessionsByWorkspace["home"] = [session]
            if alreadyLocked { lock.lockIfEnabled() } else { advance(60) }
            await store.togglePinSession(workspaceJid: "home", session: session)
            #expect(lock.isLocked)
            #expect(store.sessionsByWorkspace["home"] == [session])
            #expect(store.pinnedSessionsByKey.isEmpty)
            #expect(store.chatError == nil)
            #expect(store.platformToast == nil)
            #expect(GraceHTTPTransport.paths.isEmpty)
        }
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
            GraceHTTPTransport.interruptReply.withLock { $0 = reply }
            defer { GraceHTTPTransport.interruptReply.withLock { $0 = .interrupted } }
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
            #expect(GraceHTTPTransport.paths.count == 1)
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
            #expect(GraceHTTPTransport.paths.isEmpty)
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
            #expect(GraceHTTPTransport.paths.count == 1)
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
            #expect(GraceHTTPTransport.paths == ["/api/groups"])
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
            #expect(GraceHTTPTransport.paths.isEmpty)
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
            #expect(GraceHTTPTransport.paths.isEmpty)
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
            #expect(GraceHTTPTransport.paths.contains("/api/groups"))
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
            #expect(GraceHTTPTransport.paths.isEmpty)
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
            #expect(GraceHTTPTransport.paths.isEmpty)
        }
    }

    enum Mutation: Sendable { case create, renameWorkspace, renameSession, deleteSession }

    @Test(arguments: [Mutation.create, .renameWorkspace, .renameSession, .deleteSession])
    func lockDuringWriteBlocksSelectionAndFollowUps(_ mutation: Mutation) async throws {
        try await withMenu { store, lock, _, _ in
            store.composerText = "unsent draft"
            let gate = AsyncStream<GraceHTTPTransport.PendingWrite>.makeStream()
            GraceHTTPTransport.pendingWrite.withLock { $0 = gate.continuation }
            defer {
                GraceHTTPTransport.pendingWrite.withLock { $0 = nil }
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
                GraceHTTPTransport.pendingWrite.withLock { $0 = nil }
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
            #expect(GraceHTTPTransport.paths.count == 1)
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
            #expect(GraceHTTPTransport.paths.contains("/api/groups"))
            #expect(GraceHTTPTransport.paths.filter { $0.hasSuffix("/interrupt") }.count == 2)
            #expect(opens == 2)
            #expect(!lock.isLocked)
        }
    }
}
