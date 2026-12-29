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
        let online = LockedBox(true)
        let transport: StubHTTPTransport
        let gate = IntentRequestGate()

        init(pauseAt suffix: String? = nil, cacheRoot: URL? = nil, saved: ServerCredentials? = nil) throws {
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
                    body = #"{"agents":[{"id":"first","name":"First","created_at":"2026-01-01T00:00:00Z"},{"id":"a2","name":"Second","created_at":"2025-01-01T00:00:00Z"}]}"#
                }
                return StubHTTPTransport.response(for: request, body: body)
            }
            env = AppEnvironment(
                keychain: InMemoryCredentialStore(saved), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
                transports: HappyClawTransports(http: transport, events: URLSessionEventTransport(), persistsState: cacheRoot != nil),
                stateCacheDirectory: cacheRoot, localStoreRootDirectory: cacheRoot,
                isNetworkSatisfied: { [online] in online.value }, autoRestore: false, enableWebSocket: false,
                enableMessageDiskCache: cacheRoot != nil, registerAsActive: false, wireSystemServices: false
            )
        }

        @discardableResult
        func connect(_ state: AccountSessionState = .live) throws -> AccountSession {
            let session = env.replaceSession(state: state).next
            try configure(session)
            return session
        }

        func configure(_ session: AccountSession) throws {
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

    @Test(arguments: [false, true])
    func shortcutClearRequiresInteractiveConfirmation(windowed: Bool) async throws {
        let f = try Fixture()
        let session = try f.connect()
        let store = session.store
        let scene = windowed ? f.window() : nil
        let key = SessionAddress.runtimeJid(workspaceJid: "web:a", sessionId: "a2")
        let history = [ChatMessage(id: "prior", chatJid: key, sender: "u", senderName: "U",
                                   content: "保留历史", timestamp: "", isFromMe: false)]
        store.messagesBySessionKey[key] = history
        let requests = LockedBox<[URLRequest]>([])
        let handler = try #require(f.transport.handler)
        f.transport.handler = { request in
            requests.withLock { $0.append(request) }
            return try await handler(request)
        }
        let routes: [HCSystemRoute] = [
            .newTask(workspace: "web:a", prompt: " /clear ", newSession: false),
            .ask(prompt: "/clear", workspace: "web:a", newSession: false),
            .ask(prompt: "/CLEAR", workspace: "web:a", newSession: true)
        ]
        for route in routes {
            let sent = await f.env.routeSystemAction(route, send: true, appLock: f.lock)
            #expect(!sent)
            #expect(store.platformToast == "快捷发送不支持直接执行 /clear，请在对话窗口中确认清空")
        }
        let command = ImmutableSendCommand(accountSessionID: session.id, identityGeneration: session.identityGeneration,
                                           workspaceJid: "web:a", sessionId: "a2", explicitText: " /ClEaR\n")
        let coordinator = SystemRouteSendCoordinator(store: store, scene: scene, lock: f.lock)
        #expect(await coordinator.execute(command) == false)
        #expect(requests.value.isEmpty)
        #expect(store.pendingOutgoing.isEmpty)
        #expect(store.messagesBySessionKey[key] == history)
    }

    @Test(arguments: [false, true])
    func workspaceFilesStayUnscopedUntilDismissal(provisional: Bool) async throws {
        let f = try Fixture()
        let store = try f.connect().store
        let scene = f.window()
        store.sessionsByWorkspace["web:b"] = [SessionInfo(id: "b1", name: "B", createdAt: "")]
        let opened = await scene.applySystemRoute(.files(workspace: "web:b", path: "docs"), appLock: f.lock)
        try #require(opened)
        store.selectedWorkspaceJid = "web:b"
        store.selectedSessionId = "b1"
        scene.hasProvisionalCacheSeed = provisional
        var inputs = SceneSession.SeedSelectionInputs.cacheHydration(
            workspaces: store.workspaces, sessionsByWorkspace: store.sessionsByWorkspace,
            savedWorkspaceJid: "web:b", savedSessionId: "b1", persistsSessionState: false
        )
        inputs.needsLiveBootstrapAfterCacheHydration = false
        inputs.sceneSelectedWorkspaceJid = "web:b"
        inputs.hasProvisionalCacheSeed = provisional
        inputs.hasActiveWorkspaceFilesSheet = true
        #expect(SceneSession.resolveSeedSelection(inputs) == .noOp)
        inputs.hasActiveWorkspaceFilesSheet = false
        #expect(SceneSession.resolveSeedSelection(inputs) != .noOp)
        scene.seedSelectionSynchronouslyIfPossible()
        #expect(scene.selectedSessionId == nil)
        var hydrated = Set<String>()
        let refreshed = await SceneSession.reconcileAfterWorkspacesRefresh(
            store: store, appEnvironment: f.env, loadedWorkspaceJids: ["web:b"], hydratedSessionKeys: &hydrated
        )
        #expect(refreshed)
        #expect(hydrated.isEmpty)
        #expect(scene.showWorkspaceFilesSheet)
        #expect(scene.selectedWorkspaceJid == "web:b")
        #expect(scene.selectedSessionId == nil)
        scene.showWorkspaceFilesSheet = false
        scene.seedSelectionSynchronouslyIfPossible()
        #expect(scene.selectedSessionId == "b1")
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
    func filesProtectUnkeyedDraftAcrossWorkspaces(windowed: Bool) async throws {
        let f = try Fixture()
        let store = try f.connect().store
        let scene = windowed ? f.window() : nil
        let prompt = "未命名会话草稿"
        let attachment = OutgoingImageAttachment(data: "aA==")
        func route(_ action: HCSystemRoute) async -> Bool {
            if let scene { return await scene.applySystemRoute(action, appLock: f.lock) }
            return await store.performSystemRoute(action, appLock: f.lock)
        }
        let staged = await route(.newTask(workspace: "web:a", prompt: prompt, newSession: true))
        try #require(staged)
        if let scene {
            scene.composerAttachments = [attachment]
            scene.addPastedTextBlock("粘贴内容")
        } else {
            store.composerAttachments = [attachment]
        }
        let blocks = scene?.unkeyedPastedBlocks ?? []
        for workspace in ["web:b", "web:a"] {
            let opened = await route(.files(workspace: workspace, path: "docs"))
            let sameWorkspace = workspace == "web:a"
            #expect(opened == sameWorkspace)
            if let scene {
                #expect(scene.selectedWorkspaceJid == "web:a")
                #expect(scene.selectedSessionId == nil)
                #expect(scene.composerText == prompt)
                #expect(scene.composerAttachments.map(\.id) == [attachment.id])
                #expect(blocks.map(\.text) == ["粘贴内容"])
                #expect(scene.unkeyedPastedBlocks == blocks)
                #expect(scene.showWorkspaceFilesSheet == sameWorkspace)
                #expect(scene.pendingFilesBrowserSubpath == (sameWorkspace ? "docs" : ""))
            } else {
                #expect(store.selectedWorkspaceJid == "web:a")
                #expect(store.selectedSessionId == nil)
                #expect(store.composerText == prompt)
                #expect(store.composerAttachments.map(\.id) == [attachment.id])
                #expect(store.showWorkspaceFilesSheet == sameWorkspace)
                #expect(store.pendingFilesBrowserSubpath == (sameWorkspace ? "docs" : ""))
            }
        }
    }

    @Test(arguments: [false, true])
    func filesResetStaleSessionAndPath(windowed: Bool) async throws {
        let f = try Fixture()
        let store = try f.connect().store
        let scene = windowed ? f.window() : nil
        store.sessionsByWorkspace["web:b"] = [SessionInfo(id: "b1", name: "B", createdAt: "")]
        store.pendingFilesBrowserSubpath = "old/dir"
        scene?.pendingFilesBrowserSubpath = "old/dir"
        let image = OutgoingImageAttachment(data: "aA==")
        if let scene {
            scene.composerText = "A 草稿"
        } else {
            store.composerText = "A 草稿"
            store.composerAttachments = [image]
        }
        let a2Key = SessionAddress.runtimeJid(workspaceJid: "web:a", sessionId: "a2")
        let draftKey = store.draftKey(a2Key)
        let draft = try #require(store.draftsBySessionKey[draftKey])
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
        #expect(store.draftsBySessionKey[draftKey] == draft)
        if !windowed {
            #expect(store.composerText.isEmpty)
            #expect(store.composerAttachments.isEmpty)
            #expect(store.draftsBySessionKey[draftKey]?.text == "A 草稿")
            #expect(store.attachmentsBySessionKey[a2Key]?.map(\.id) == [image.id])
            await open("web:a", "", expected: "")
            await open("web:b", "docs", expected: "docs")
        }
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

    @Test func deferredRestoreRejectsInteractiveLogin() async throws {
        let f = try Fixture()
        f.env.awaitingProtectedData = true
        var steps = 0
        let outcome = await f.env.executeIntentRoute(task, send: true, appLock: f.lock) {
            steps += 1
            try f.connect()
        }
        #expect(steps == 1)
        #expect(outcome == .unavailable)
        #expect(f.posts.value.isEmpty)
        #expect(f.env.activeStore.pendingOutgoing.isEmpty)
    }

    @Test(arguments: [false, true])
    func protectedDataWaitBindsOnlySavedAccount(switchAccount: Bool) async throws {
        let saved = ServerCredentials(serverURL: "https://intent.example", username: "alice", sessionToken: "fixture")
        let f = try Fixture(saved: saved)
        f.env.awaitingProtectedData = true
        var steps = 0
        let outcome = await f.env.executeIntentRoute(task, send: true, appLock: f.lock, maxWaitIterations: 2) {
            steps += 1
            if steps == 1 {
                // Exercise real credential lookup and session creation. Drive verification ourselves
                // before the spawned MainActor task can start network authentication.
                let restore = try #require(f.env.restoreSavedAccountSession())
                restore.cancel()
                let restored = try #require(f.env.currentSession)
                #expect(f.env.restoredAccountSessionID == restored.id)
            } else if switchAccount {
                try f.connect()
                #expect(f.env.restoredAccountSessionID == nil)
            } else {
                let restored = try #require(f.env.currentSession)
                try f.configure(restored)
                restored.store.ownership.transition(to: .verified(userId: "alice"))
                restored.markLive()
            }
        }
        #expect(steps == 2)
        if switchAccount {
            #expect(outcome == .unavailable)
            #expect(f.posts.value.isEmpty)
        } else {
            #expect(outcome == .succeeded)
            try f.checkDelivery()
        }
    }

    @Test func windowWithoutSessionFallsBackToFirstInsteadOfStoreSelection() async throws {
        let f = try Fixture()
        let store = try f.connect().store
        let scene = f.window()
        scene.selectedSessionId = nil
        #expect(await f.env.routeSystemAction(task, send: true, appLock: f.lock))
        try f.checkDelivery(session: "first")
        #expect(scene.selectedSessionId == nil)
        #expect(store.selectedSessionId == "a2")
    }

    @Test func intentCannotQueueBehindExistingHead() async throws {
        let f = try Fixture()
        let session = try f.connect()
        let store = session.store
        let enabled = await f.lock.setEnabled(true)
        try #require(enabled)
        let head = PendingOutgoingMessage(
            id: "existing", sessionKey: "web:a#agent:a2", content: "已有消息", attachments: [], mode: .queue,
            timestamp: HCISO8601.plain.string(from: store.now()), isSending: false
        )
        store.pendingOutgoing[head.id] = head
        let sent = await f.env.routeSystemAction(task, send: true, appLock: f.lock)
        #expect(!sent)
        #expect(Array(store.pendingOutgoing.keys) == [head.id])
        #expect(f.posts.value.isEmpty)
        f.lock.lockIfEnabled()
        await session.outboxCoordinator.drainPendingOutbox()
        // The ordinary head retains its own retry policy. No intent may follow it.
        let posts = f.posts.value
        try #require(posts.count == 1)
        let body = try #require(posts.first?.httpBody)
        let json = try JSONSerialization.jsonObject(with: body) as? [String: Any]
        #expect(json?["content"] as? String == head.content)
        #expect(store.pendingOutgoing.isEmpty)
    }

    @Test func offlineIntentDoesNotReplayOnReconnect() async throws {
        let f = try Fixture()
        let session = try f.connect()
        let enabled = await f.lock.setEnabled(true)
        try #require(enabled)
        f.online.value = false
        let sent = await f.env.routeSystemAction(task, send: true, appLock: f.lock)
        #expect(!sent)
        #expect(session.store.pendingOutgoing.isEmpty)
        f.lock.lockIfEnabled()
        f.online.value = true
        await session.outboxCoordinator.drainPendingOutbox(resetRetryBudget: true)
        #expect(f.posts.value.isEmpty)
    }

    @Test func exhaustedIntentRequiresManualRetryEvenAfterReload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            HCStateCache.flush()
            try? FileManager.default.removeItem(at: root)
        }
        let f = try Fixture(pauseAt: "/messages", cacheRoot: root)
        let session = try f.connect()
        let store = session.store
        store.serverURLString = "https://intent.example"
        store.activateIdentity(serverURL: store.serverURLString, username: "alice")
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "user", username: "alice"))
        try #require(store.maySubmitOutbox)
        let directory = try #require(store.outboxDirectory)
        let enabled = await f.lock.setEnabled(true)
        try #require(enabled)
        let handler = try #require(f.transport.handler)
        f.transport.handler = { request in
            let response = try await handler(request)
            if request.httpMethod == "POST", request.url?.path == "/api/messages" {
                throw URLError(.networkConnectionLost)
            }
            return response
        }
        let sent = await f.sendWhilePaused(task) {
            // Simulate reloading a snapshot written while the first request is in flight.
            let snapshot = try? OwnedOutbox.load(in: directory, owner: "user", now: store.now())
            #expect(snapshot?.items.first?.canAutoRetry == false)
        }
        #expect(!sent)
        #expect(f.posts.value.count == 2)
        let pending = try #require(store.pendingOutgoing.values.first)
        #expect(!pending.canAutoRetry && !pending.isWaitingAutoRetry)
        #expect(store.sharedData.outboxRetryTasks.isEmpty)
        f.lock.lockIfEnabled()
        store.pendingOutgoing.removeAll()
        store.loadPersistedOutbox()
        #expect(store.pendingOutgoing[pending.id]?.canAutoRetry == false)
        await session.outboxCoordinator.drainPendingOutbox(resetRetryBudget: true)
        #expect(f.posts.value.count == 2)
    }

    @Test(arguments: [false, true])
    func lockBeforeFirstDispatchRemovesBothOutboxCopies(lockAfterPersist: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            HCStateCache.flush()
            try? FileManager.default.removeItem(at: root)
        }
        let f = try Fixture(cacheRoot: root)
        let server = "https://intent.example"
        let identity = try AccountIdentityKey(serverURL: server, userId: "alice")
        let local = try LocalStore.open(account: identity, rootDirectory: root)
        let session = f.env.replaceSession(serverURL: server, username: "alice", localStore: local).next
        do {
            try f.configure(session)
            let store = session.store
            store.serverURLString = server
            store.activateIdentity(serverURL: server, username: "alice")
            store.reconcileAuthenticatedAccountUser(UserPublic(id: "user", username: "alice"))
            await store.ownership.verification?.value
            try #require(store.maySubmitOutbox)
            let directory = try #require(store.outboxDirectory)
            let enabled = await f.lock.setEnabled(true)
            try #require(enabled)
            let key = SessionAddress.runtimeJid(workspaceJid: "web:a", sessionId: "a2")
            let pending = PendingOutgoingMessage(
                id: "never-dispatched", sessionKey: key, content: "取消", attachments: [], mode: .queue,
                timestamp: HCISO8601.plain.string(from: store.now()), isSending: false, draftClearedOnPersist: true
            )
            let sent = await session.outboxCoordinator.enqueueOutgoing(pending, onPersisted: {
                #expect(store.pendingOutgoing[pending.id] != nil)
                if lockAfterPersist { f.lock.lockIfEnabled() }
            }, allowAutoRetry: false, admitDelivery: {
                if store.sendingSessionKeys.contains(key) { f.lock.lockIfEnabled() }
                return !f.lock.effectiveIsLocked
            })
            #expect(f.lock.effectiveIsLocked)
            #expect(!sent)
            #expect(f.posts.value.isEmpty)
            #expect(store.pendingOutgoing.isEmpty)
            await session.activeEventRouter.drainPendingWrites()
            let reader = try #require(session.localStoreReader)
            let rows = try await reader.fetchOutbox()
            #expect(rows.isEmpty)
            let manifest = try OwnedOutbox.load(in: directory, owner: "user", now: store.now())
            #expect(manifest?.items.isEmpty ?? true)
            store.restoreOwnedOutbox(rows)
            store.loadPersistedOutbox(mergeIntoExisting: true)
            #expect(store.pendingOutgoing.isEmpty)
        } catch {
            await session.closeAndWait(reason: .cancelled)
            throw error
        }
        await session.closeAndWait(reason: .cancelled)
    }

    @Test func lockAfterTransientFailureStopsClientRetryAndOutboxBackoff() async throws {
        let f = try Fixture()
        let store = try f.connect().store
        let enabled = await f.lock.setEnabled(true)
        try #require(enabled)
        let handler = try #require(f.transport.handler)
        f.transport.handler = { [lock = f.lock, posts = f.posts] request in
            if request.httpMethod == "POST", request.url?.path == "/api/messages" {
                posts.withLock { $0.append(request) }
                await lock.lockIfEnabled()
                throw URLError(.networkConnectionLost)
            }
            return try await handler(request)
        }
        let outcome = await f.env.executeIntentRoute(task, send: true, appLock: f.lock)
        #expect(outcome == .appLocked)
        #expect(f.posts.value.count == 1)
        #expect(store.pendingOutgoing.count == 1)
        #expect(store.pendingOutgoing.values.allSatisfy { !$0.canAutoRetry && !$0.isWaitingAutoRetry && !$0.isSending })
        #expect(store.sharedData.outboxRetryTasks.isEmpty)
    }

    @Test func lockDuringSuccessfulPostAcknowledgesWithoutReportingSuccess() async throws {
        let f = try Fixture(pauseAt: "/messages")
        let store = try f.connect().store
        let enabled = await f.lock.setEnabled(true)
        try #require(enabled)
        let operation = Task {
            let outcome = await f.env.executeIntentRoute(task, send: true, appLock: f.lock)
            await f.gate.finish()
            return outcome
        }
        let arrived = await f.gate.waitForRequest()
        #expect(arrived)
        f.lock.lockIfEnabled()
        await f.gate.finish()
        let outcome = await operation.value
        #expect(outcome == .appLocked)
        try f.checkDelivery()
        #expect(store.pendingOutgoing.isEmpty)
        #expect(store.messagesBySessionKey["web:a#agent:a2"]?.last?.id == "sent")
    }

    @Test func explicitSendHydratesColdHistoryBeforePersistingConfirmation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            HCStateCache.flush()
            try? FileManager.default.removeItem(at: root)
        }
        let f = try Fixture(cacheRoot: root)
        let store = try f.connect().store
        store.serverURLString = "https://intent.example"
        store.activateIdentity(serverURL: store.serverURLString, username: "alice")
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "user", username: "alice"))
        try #require(store.maySubmitOutbox)
        let key = SessionAddress.runtimeJid(workspaceJid: "web:a", sessionId: "a2")
        let cacheKey = SessionMessageCacheCoordinator.sessionMessagesCacheKey(for: key, store: store)
        let directory = try #require(store.stateCacheDirectory)
        let history = ["m1", "m2"].map { id in
            ChatMessage(id: id, chatJid: key, sender: "user", senderName: "Alice",
                        content: id, timestamp: "2025-01-01T00:00:00Z", isFromMe: false)
        }
        HCStateCache.saveIfChanged(cacheKey, value: history, in: directory)
        HCStateCache.flush()
        try #require(store.messagesBySessionKey[key] == nil)
        store.composerText = "保留草稿"
        #expect(await f.env.routeSystemAction(task, send: true, appLock: f.lock))
        try f.checkDelivery()
        HCStateCache.flush()
        let persisted = HCStateCache.load(cacheKey, as: [ChatMessage].self, in: directory)
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["m1", "m2", "sent"])
        #expect(persisted?.map(\.id) == ["m1", "m2", "sent"])
        #expect(store.selectedWorkspaceJid == "web:a")
        #expect(store.selectedSessionId == "a2")
        #expect(store.composerText == "保留草稿")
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
