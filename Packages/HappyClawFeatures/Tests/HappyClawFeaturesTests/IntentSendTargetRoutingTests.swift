import Foundation
import HappyClawChatUI
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import Testing

private actor IntentRequestGate {
    private var arrival: CheckedContinuation<Bool, Never>?
    private var response: CheckedContinuation<Void, Never>?
    private var finished = false

    func pause() async {
        guard !finished else { return }
        await withCheckedContinuation { continuation in
            response = continuation
            arrival?.resume(returning: true)
            arrival = nil
        }
    }

    func waitForRequest() async -> Bool {
        if response != nil { return true }
        if finished { return false }
        return await withCheckedContinuation { arrival = $0 }
    }

    func finish() {
        finished = true
        arrival?.resume(returning: false)
        arrival = nil
        response?.resume()
        response = nil
    }
}

@MainActor
struct IntentSendTargetRoutingTests {
    private let task = HCSystemRoute.newTask(workspace: "web:a", prompt: " 显式意图指令 ", newSession: false)
    private let ask = HCSystemRoute.ask(prompt: "显式意图指令", workspace: nil, newSession: false)

    @MainActor
    private final class Fixture {
        let env: AppEnvironment
        let lock: AppLockCoordinator
        let posts = LockedBox<[URLRequest]>([])
        let transport: StubHTTPTransport
        let gate = IntentRequestGate()

        init(pauseAt suffix: String? = nil) throws {
            let defaults = try #require(TestDefaults.suite(named: "intent-route-\(UUID())"))
            defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
            lock = AppLockCoordinator(userDefaults: defaults, authenticator: { _ in .succeeded })
            transport = StubHTTPTransport { [posts, gate] request in
                let path = request.url?.path ?? ""
                if let suffix, path.hasSuffix(suffix) { await gate.pause() }
                let body: String
                if path.hasSuffix("/messages"), request.httpMethod == "POST" {
                    posts.withLock { $0.append(request) }
                    body = #"{"messageId":"sent"}"#
                } else if path.hasSuffix("/groups") {
                    body = #"{"groups":{"web:a":{"name":"A","folder":"a"}}}"#
                } else if path.hasSuffix("/sessions"), request.httpMethod == "POST" {
                    body = #"{"session":{"id":"created","name":"New"}}"#
                } else {
                    body = #"{"agents":[{"id":"first","name":"First","created_at":"2026-01-01"},{"id":"a2","name":"Second","created_at":"2025-01-01"}]}"#
                }
                return StubHTTPTransport.response(for: request, body: body)
            }
            env = AppEnvironment(
                keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
                transports: HappyClawTransports(http: transport, events: URLSessionEventTransport(), persistsState: false),
                isNetworkSatisfied: { true }, autoRestore: false, enableWebSocket: false,
                enableMessageDiskCache: false, registerAsActive: false, wireSystemServices: false
            )
        }

        @discardableResult
        func connect(_ state: AccountSessionState = .live) throws -> AccountSession {
            let session = env.replaceSession(state: state).next
            let store = session.store
            let url = try #require(URL(string: "https://intent.example"))
            store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "test", transport: transport)
            store.connectionState = .connected(demo: false)
            store.workspaces = [
                WorkspaceGroup(jid: "web:a", name: "A", folder: "a", isHome: true),
                WorkspaceGroup(jid: "web:b", name: "B", folder: "b", isHome: false)
            ]
            store.selectedWorkspaceJid = "web:a"
            store.selectedSessionId = "a2"
            return session
        }

        func window() -> SceneSession {
            let scene = env.makeSceneSession()
            _ = env.sceneRegistry.updatePhase(scene: scene.id, phase: .active)
            scene.selectedWorkspaceJid = "web:a"
            scene.selectedSessionId = "a2"
            return scene
        }

        func checkDelivery(session: String = "a2") throws {
            let requests = posts.value
            try #require(requests.count == 1)
            #expect(requests[0].url?.path == "/api/messages")
            let data = try #require(requests[0].httpBody)
            let object = try JSONSerialization.jsonObject(with: data)
            let json = try #require(object as? [String: Any])
            #expect(json["chatJid"] as? String == "web:a")
            #expect(json["agentId"] as? String == session)
            #expect(json["content"] as? String == "显式意图指令")
            #expect(json["followUpBehavior"] as? String == "queue")
            #expect(json["attachments"] == nil)
        }

        func sendWhilePaused(_ route: HCSystemRoute, change: () -> Void) async -> Bool {
            let operation = Task {
                let result = await env.routeSystemAction(route, send: true, appLock: lock)
                await gate.finish()
                return result
            }
            let arrived = await gate.waitForRequest()
            #expect(arrived)
            if arrived { change() }
            await gate.finish()
            return await operation.value
        }
    }

    @Test(arguments: [false, true], [false, true])
    func explicitSendLeavesEditorsIntact(windowed: Bool, useAsk: Bool) async throws {
        let f = try Fixture(pauseAt: "/messages")
        let store = try f.connect().store
        let scene = windowed ? f.window() : nil
        let key = SessionAddress.runtimeJid(workspaceJid: "web:a", sessionId: "a2")
        let quote = ChatMessage(id: "quote", chatJid: key, sender: "u", senderName: "U",
                                content: "引用", timestamp: "", isFromMe: false)
        let image = OutgoingImageAttachment(data: "aA==")
        store.composerText = "未发送草稿"
        store.composerAttachments = [image]
        store.replyingToMessageBySessionKey[key] = quote
        scene?.composerText = "未发送草稿"
        scene?.composerAttachments = [image]
        scene?.addPastedTextBlock("粘贴内容")
        scene?.replyingToMessageBySessionKey[key] = quote
        let blocks = scene?.composerPastedBlocks ?? []
        store.draftsBySessionKey[store.draftKey(key)] = SyncedDraft(text: "已保存草稿")
        let drafts = store.draftsBySessionKey
        if windowed { store.selectedSessionId = "first" }

        let sent = await f.sendWhilePaused(useAsk ? ask : task) {
            let pending = store.pendingOutgoing.values.first
            #expect(pending?.sessionKey == key)
            #expect(pending?.originWindow == scene?.id.rawValue)
            #expect(pending?.draftText == nil)
            #expect(pending?.draftUpdatedAt == nil)
            #expect(pending?.quotedReply == nil)
            #expect(pending?.draftClearedOnPersist == true)
        }
        #expect(sent)
        try f.checkDelivery()
        #expect(store.pendingOutgoing.isEmpty)
        #expect(store.composerText == "未发送草稿")
        #expect(store.composerAttachments.map(\.id) == [image.id])
        #expect(store.replyingToMessageBySessionKey[key]?.id == quote.id)
        #expect(store.draftsBySessionKey == drafts)
        if let scene {
            #expect(scene.composerText == "未发送草稿")
            #expect(scene.composerAttachments.map(\.id) == [image.id])
            #expect(blocks.map(\.text) == ["粘贴内容"])
            #expect(scene.composerPastedBlocks == blocks)
            #expect(scene.replyingToMessageBySessionKey[key]?.id == quote.id)
        }
    }

    @Test func directStoreCreationDoesNotSelectOrClearDraft() async throws {
        let f = try Fixture()
        let store = try f.connect().store
        store.composerText = "保留"
        let route = HCSystemRoute.ask(prompt: "显式意图指令", workspace: nil, newSession: true)
        #expect(await store.performSystemRoute(route, send: true, appLock: f.lock))
        try f.checkDelivery(session: "created")
        #expect(store.selectedSessionId == "a2")
        #expect(store.composerText == "保留")
    }

    @Test func staleCommandsAndBusySessionsAreRejected() async throws {
        let f = try Fixture()
        let session = try f.connect()
        let store = session.store
        let coordinator = SystemRouteSendCoordinator(store: store, lock: f.lock)
        func command(_ id: AccountSessionID, _ generation: UUID) -> ImmutableSendCommand {
            ImmutableSendCommand(accountSessionID: id, identityGeneration: generation,
                                 workspaceJid: "web:a", sessionId: "a2", explicitText: "explicit")
        }
        #expect(await coordinator.execute(command(AccountSessionID(), session.identityGeneration)) == false)
        #expect(await coordinator.execute(command(session.id, UUID())) == false)
        let valid = command(session.id, session.identityGeneration)
        store.sendingSessionKeys.insert(valid.sessionKey)
        #expect(await coordinator.execute(valid) == false)
        store.sendingSessionKeys.remove(valid.sessionKey)
        store.stagingSessionKeys.insert(valid.sessionKey)
        #expect(await coordinator.execute(valid) == false)
        #expect(f.posts.value.isEmpty)
        #expect(store.pendingOutgoing.isEmpty)
    }

    @Test(arguments: ["/groups", "/agents", "/sessions"], [false, true])
    func changedBindingCancelsResolution(endpoint: String, windowed: Bool) async throws {
        let f = try Fixture(pauseAt: endpoint)
        let old = try f.connect()
        let scene = windowed ? f.window() : nil
        defer { scene?.disconnect() }
        if endpoint == "/groups" { old.store.workspaces = [] }
        let route = HCSystemRoute.newTask(workspace: "web:a", prompt: "不要发送", newSession: endpoint == "/sessions")
        let sent = await f.sendWhilePaused(route) {
            if endpoint == "/agents" {
                f.env.replaceSession().next.store.connectionState = .connected(demo: false)
            } else {
                old.store.ownership.invalidate()
            }
        }
        #expect(!sent)
        #expect(f.posts.value.isEmpty)
        #expect(old.store.pendingOutgoing.isEmpty)
        #expect(f.env.activeStore.pendingOutgoing.isEmpty)
    }

    @Test(arguments: [false, true])
    func selectionDriftCannotRedirectSend(windowed: Bool) async throws {
        let f = try Fixture(pauseAt: "/agents")
        let store = try f.connect().store
        let scene = windowed ? f.window() : nil
        let sent = await f.sendWhilePaused(ask) {
            scene?.selectedWorkspaceJid = "web:b"
            scene?.selectedSessionId = "b1"
            store.selectedWorkspaceJid = "web:b"
            store.selectedSessionId = "b1"
        }
        #expect(sent)
        try f.checkDelivery()
        #expect((scene?.selectedWorkspaceJid ?? store.selectedWorkspaceJid) == "web:b")
        #expect((scene?.selectedSessionId ?? store.selectedSessionId) == "b1")
    }

    @Test(arguments: [false, true])
    func filesResetStaleSessionAndPath(windowed: Bool) async throws {
        let f = try Fixture()
        let store = try f.connect().store
        let scene = windowed ? f.window() : nil
        store.sessionsByWorkspace["web:b"] = [SessionInfo(id: "b1", name: "B", createdAt: "")]
        store.pendingFilesBrowserSubpath = "old/dir"
        scene?.pendingFilesBrowserSubpath = "old/dir"
        scene?.composerText = "A 草稿"
        func open(_ workspace: String, _ path: String, expected: String, session: String? = nil) async {
            let route = HCSystemRoute.files(workspace: workspace, path: path)
            if let scene {
                #expect(await scene.applySystemRoute(route, appLock: f.lock))
                #expect(scene.selectedWorkspaceJid == workspace)
                #expect(scene.selectedSessionId == session)
                #expect(scene.pendingFilesBrowserSubpath == expected)
                #expect(scene.showWorkspaceFilesSheet)
                #expect(scene.composerText.isEmpty)
            } else {
                #expect(await SystemIntegrationCoordinator.performSystemRoute(route, appLock: f.lock, on: store))
                #expect(store.selectedWorkspaceJid == workspace)
                #expect(store.selectedSessionId == session)
                #expect(store.pendingFilesBrowserSubpath == expected)
                #expect(store.showWorkspaceFilesSheet)
            }
        }
        await open("web:b", "docs", expected: "docs")
        for empty in ["", "   ", "/"] {
            await open("web:b", " /src/app/ ", expected: "src/app")
            await open("web:b", empty, expected: "")
        }
        if let scene { scene.selectedSessionId = "stale" } else { store.selectedSessionId = "stale" }
        await open("web:b", "docs", expected: "docs")
        if let scene { scene.selectedSessionId = "b1" } else { store.selectedSessionId = "b1" }
        await open("web:b", "docs", expected: "docs", session: "b1")
        await open("web:a", "", expected: "")
    }

    @Test(arguments: [false, true], ["switch", "signOut", "lock", "verify", "mismatch"])
    func coldStartPinsAccount(authenticating: Bool, event: String) async throws {
        let f = try Fixture()
        let initial = try f.connect(authenticating ? .live : .restoring)
        if authenticating { initial.store.connectionState = .authenticating }
        if event == "lock" {
            let enabled = await f.lock.setEnabled(true)
            try #require(enabled)
        }
        let generation = initial.identityGeneration
        var steps = 0
        let outcome = await f.env.executeIntentRoute(
            task, send: true, appLock: f.lock,
            expectedAccountID: event == "mismatch" ? AccountSessionID() : nil
        ) {
            steps += 1
            switch event {
            case "switch": try f.connect()
            case "signOut": _ = f.env.closeCurrentSession(reason: .signOut())
            case "lock": f.lock.lockIfEnabled()
            case "verify":
                initial.store.ownership.transition(to: .verified(userId: "alice"))
                initial.markLive()
                initial.store.connectionState = .connected(demo: false)
            default: Issue.record("Mismatched account must not wait")
            }
        }
        #expect(steps == (event == "mismatch" ? 0 : 1))
        if event == "verify" {
            #expect(outcome == .succeeded)
            #expect(initial.identityGeneration != generation)
            try f.checkDelivery()
        } else {
            #expect(outcome == (event == "lock" ? .appLocked : .unavailable))
            #expect(f.posts.value.isEmpty)
            #expect(initial.store.pendingOutgoing.isEmpty)
            #expect(f.env.activeStore.pendingOutgoing.isEmpty)
        }
    }

    @Test func signedOutIntentCannotWaitForInteractiveLogin() async throws {
        let f = try Fixture()
        let outcome = await f.env.executeIntentRoute(task, send: true, appLock: f.lock) {
            Issue.record("Signed-out intent waited for a new account")
            try f.connect()
        }
        #expect(outcome == .unavailable)
        #expect(f.posts.value.isEmpty)
    }

    @Test func protectedDataWaitBindsFirstRestoredAccount() async throws {
        let f = try Fixture()
        f.env.awaitingProtectedData = true
        var steps = 0
        let outcome = await f.env.executeIntentRoute(task, send: true, appLock: f.lock) {
            steps += 1
            try f.connect(steps == 1 ? .restoring : .live)
        }
        #expect(steps == 2)
        #expect(outcome == .unavailable)
        #expect(f.posts.value.isEmpty)
    }

    @Test func lockDuringResolutionPreventsEnqueue() async throws {
        let f = try Fixture(pauseAt: "/agents")
        let store = try f.connect().store
        let enabled = await f.lock.setEnabled(true)
        try #require(enabled)
        let sent = await f.sendWhilePaused(task) { f.lock.lockIfEnabled() }
        #expect(!sent)
        #expect(f.posts.value.isEmpty)
        #expect(store.pendingOutgoing.isEmpty)
    }

    @Test func mountWaitEndsWhenOwnershipIsVerified() async throws {
        let f = try Fixture()
        let session = try f.connect()
        session.store.sharedData.activeSessionPersistsState = true
        session.isMountingLocalStore = true
        var steps = 0
        let outcome = await f.env.executeIntentRoute(.pending, appLock: f.lock, maxWaitIterations: 1) {
            steps += 1
            session.store.ownership.transition(to: .verified(userId: "alice"))
            session.isMountingLocalStore = false
        }
        #expect(steps == 1)
        #expect(outcome == .succeeded)
    }

    @Test func staleExpectationsCannotClaimAnExistingPendingRoute() async throws {
        let f = try Fixture()
        let session = try f.connect()
        let route = HCSystemRoute.files(workspace: nil, path: "")
        #expect(await f.env.routeSystemActionForIntent(route, appLock: f.lock))
        let wrongSession = await f.env.routeSystemActionForIntent(
            route, appLock: f.lock, expectedAccountID: AccountSessionID()
        )
        let wrongGeneration = await f.env.routeSystemActionForIntent(
            route, appLock: f.lock, expectedAccountID: session.id, expectedIdentityGeneration: UUID()
        )
        #expect(!wrongSession)
        #expect(!wrongGeneration)
    }
}
