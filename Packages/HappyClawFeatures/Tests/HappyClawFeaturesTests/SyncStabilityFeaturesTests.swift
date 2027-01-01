import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import Testing

private actor FeaturesTestGate {
    private var enteredCount = 0
    private var enterWaiters: [(target: Int, cont: CheckedContinuation<Void, Never>)] = []
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func enterAndWait() async {
        enteredCount += 1
        let ready = enterWaiters.filter { enteredCount >= $0.target }
        enterWaiters.removeAll { enteredCount >= $0.target }
        for item in ready { item.cont.resume() }
        if released { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitUntilEntered(count: Int = 1) async {
        if enteredCount >= count { return }
        await withCheckedContinuation { enterWaiters.append((count, $0)) }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }
}

private final class AsyncStubHTTPTransport: HTTPTransport, @unchecked Sendable {
    var handler: (@Sendable (URLRequest) async throws -> (Int, String))?

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (status, body) = try await (handler?(request) ?? (200, "{}"))
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        return (Data(body.utf8), response)
    }
}

@Suite("Sync stability features regressions (FLP-489)", .timeLimit(.minutes(1)))
@MainActor
struct SyncStabilityFeaturesTests {
    private let wsJid = "web:w1"
    private let keyA = "web:w1#agent:sA"
    private let keyB = "web:w1#agent:sB"
    private let fixedNow = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeEnvironmentAndSession(
        transport: any HTTPTransport,
        serverURL: String = "https://sync.example",
        userId: String = "user-a",
        username: String = "alice"
    ) throws -> (env: AppEnvironment, session: AccountSession, defaults: UserDefaults, suite: String, root: URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let suite = "io.happyclaw.sync.stability.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let env = AppEnvironment(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: root.appendingPathComponent("cache"),
            localStoreRootDirectory: root.appendingPathComponent("local"),
            outboxDirectory: root.appendingPathComponent("outbox"),
            outboxRetryDelays: [.zero],
            isNetworkSatisfied: { true },
            now: { self.fixedNow },
            autoRestore: false,
            enableWebSocket: false,
            enableMessageDiskCache: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: serverURL,
            username: username
        )
        session.store.apiClient = session.store.makeAPIClient(
            baseURL: URL(string: serverURL)!,
            sessionToken: "tok"
        )
        session.store.connectionState = AppStore.ConnectionState.connected(demo: false)
        session.store.activateIdentity(serverURL: serverURL, username: username)
        session.store.reconcileAuthenticatedAccountUser(UserPublic(id: userId, username: username))
        session.store.workspaces = [WorkspaceGroup(jid: wsJid, name: "Main", folder: "w1")]
        session.store.sessionsByWorkspace[wsJid] = [
            SessionInfo(id: "sA", name: "Session A", status: "idle", createdAt: "2026-12-09T09:00:00Z"),
            SessionInfo(id: "sB", name: "Session B", status: "idle", createdAt: "2026-12-09T09:01:00Z"),
        ]
        return (env, session, defaults, suite, root)
    }

    @Test("D4-04: push route to uncached session B during resync of session A fetches B and clears loading")
    func pushRouteToUncachedSessionDuringResyncOfOtherSessionFetchesAndClearsLoading() async throws {
        let resyncGate = FeaturesTestGate()
        let transport = AsyncStubHTTPTransport()
        transport.handler = { request in
            let path = request.url?.path ?? ""
            let query = request.url?.query ?? ""
            if path == "/api/groups" {
                return (200, #"{"groups":{"web:w1":{"name":"Main","folder":"w1","is_home":true}},"sessions_by_group":{"web:w1":[{"id":"sA","name":"Session A","status":"idle","created_at":"2026-12-09T09:00:00Z"},{"id":"sB","name":"Session B","status":"idle","created_at":"2026-12-09T09:01:00Z"}]}}"#)
            }
            if path.hasSuffix("/sessions") {
                return (200, #"{"sessions":[{"id":"sA","name":"Session A","status":"idle","createdAt":"2026-12-09T09:00:00Z"},{"id":"sB","name":"Session B","status":"idle","createdAt":"2026-12-09T09:01:00Z"}]}"#)
            }
            if path.hasSuffix("/hydrate") && query.contains("sB") {
                return (200, #"{"messages":[{"id":"mB1","chat_jid":"web:w1#agent:sB","sender":"assistant","sender_name":"HappyClaw","content":"hello B","timestamp":"2026-12-09T10:00:00Z","is_from_me":true}],"hasMore":false,"followUps":[]}"#)
            }
            if path.hasSuffix("/messages") && query.contains("sA") {
                await resyncGate.enterAndWait()
                return (200, #"{"messages":[],"hasMore":false}"#)
            }
            if path.hasSuffix("/messages") && query.contains("sB") {
                return (200, #"{"messages":[{"id":"mB1","chat_jid":"web:w1#agent:sB","sender":"assistant","sender_name":"HappyClaw","content":"hello B","timestamp":"2026-12-09T10:00:00Z","is_from_me":true}],"hasMore":false}"#)
            }
            if path.hasSuffix("/follow-ups") {
                return (200, #"{"items":[]}"#)
            }
            if path.hasSuffix("/context-usage") {
                return (200, #"{"usedTokens":10,"maxTokens":1000,"percent":1}"#)
            }
            return (200, "{}")
        }

        let (env, session, defaults, suite, root) = try makeEnvironmentAndSession(transport: transport)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let scene = env.makeSceneSession(isMainWindow: true)
        scene.updatePhase(.active)
        await scene.selectSession(workspaceJid: wsJid, sessionId: "sA", loadContent: false)
        #expect(session.store.messagesBySessionKey[keyB] == nil)

        // Start a resync scoped to visible session A and pause it in flight.
        let resyncTask = session.mountedSyncCoordinator.handle(.sequenceGap, visibleSessionKeys: [keyA])
        await resyncGate.waitUntilEntered()
        #expect(session.isResyncInFlight)
        #expect(session.isSessionContentLoadOrResyncInFlight(for: keyA))
        #expect(!session.isSessionContentLoadOrResyncInFlight(for: keyB))

        // User taps a push notification for uncached session B while session A is resyncing.
        let routed = await env.routeSystemAction(
            .session(workspace: wsJid, id: "sB"),
            send: false,
            expectedAccountID: session.id
        )
        #expect(routed)
        #expect(scene.selectedSessionId == "sB")
        // Session B MUST have fetched its messages and cleared loadingMessageKeys (never stuck!).
        #expect(session.store.messagesBySessionKey[keyB]?.map(\.id) == ["mB1"])
        #expect(!session.store.loadingMessageKeys.contains(keyB))

        await resyncGate.release()
        await resyncTask?.value
        await session.closeAndWait(reason: .switchAccount)
    }

    @Test("D4-05: delayed HTTP send receipt does not resurrect tombstoned deleted message or queue/run")
    func delayedHTTPSendReceiptDoesNotResurrectTombstonedDeletedMessage() async throws {
        let sendGate = FeaturesTestGate()
        let transport = AsyncStubHTTPTransport()
        transport.handler = { request in
            if request.httpMethod == "POST", request.url?.path == "/api/messages" {
                await sendGate.enterAndWait()
                return (200, #"{"messageId":"srv-msg-1","timestamp":"2026-12-09T10:00:00Z","disposition":"queued","runId":"run-ghost"}"#)
            }
            return (200, #"{"items":[]}"#)
        }

        let (_, session, defaults, suite, root) = try makeEnvironmentAndSession(transport: transport)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = session.store
        store.selectedWorkspaceJid = wsJid
        store.selectedSessionId = "sA"

        let pending = PendingOutgoingMessage(
            id: "cid-del-1",
            sessionKey: keyA,
            content: "will be deleted elsewhere",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-09T10:00:00Z",
            createdAt: fixedNow,
            isSending: false
        )
        let sendTask = Task { await session.outboxCoordinator.enqueueOutgoing(pending) }
        await sendGate.waitUntilEntered()

        // While HTTP POST is still in flight, WS delivers echo and then another device deletes it.
        let echoMsg = ChatMessage(
            id: "srv-msg-1",
            chatJid: keyA,
            sender: "user-a",
            senderName: "Alice",
            content: "will be deleted elsewhere",
            timestamp: "2026-12-09T10:00:00Z",
            isFromMe: false,
            clientMessageId: "cid-del-1"
        )
        store.applyCommittedSocketEvent(.newMessage(chatJid: keyA, message: echoMsg))
        #expect(store.messagesBySessionKey[keyA]?.map(\.id) == ["srv-msg-1"])

        store.applyCommittedSocketEvent(.messageDeleted(chatJid: keyA, messageId: "srv-msg-1"))
        #expect(store.messagesBySessionKey[keyA]?.isEmpty == true)
        #expect(store.sharedData.threadLedger.isTombstoned("srv-msg-1", for: keyA))

        // Now release the delayed HTTP send receipt.
        await sendGate.release()
        let delivered = await sendTask.value
        #expect(delivered)
        #expect(store.pendingOutgoing["cid-del-1"] == nil)
        // Must NOT resurrect srv-msg-1 into messages, follow-ups, or active run state!
        #expect(store.messagesBySessionKey[keyA]?.isEmpty == true)
        #expect(store.followUpsBySessionKey[keyA]?.isEmpty ?? true)
        #expect(store.activeRunIdBySessionKey[keyA] == nil)

        await session.closeAndWait(reason: .switchAccount)
    }

    @Test("D4-06: delayed /clear HTTP receipt clears pre-clear rows while preserving post-clear messages, follow-ups, and streaming turn")
    func delayedClearHTTPReceiptPreservesPostClearMessagesFollowUpsAndStreamingTurn() async throws {
        let clearGate = FeaturesTestGate()
        let transport = AsyncStubHTTPTransport()
        transport.handler = { request in
            if request.httpMethod == "POST", request.url?.path == "/api/messages" {
                await clearGate.enterAndWait()
                return (200, #"{"cleared":true}"#)
            }
            return (200, "{}")
        }

        let (_, session, defaults, suite, root) = try makeEnvironmentAndSession(transport: transport)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = session.store
        store.selectedWorkspaceJid = wsJid
        store.selectedSessionId = "sA"

        // Seed pre-clear message.
        let preMsg = ChatMessage(
            id: "m-before",
            chatJid: keyA,
            sender: "user-a",
            senderName: "Alice",
            content: "old message",
            timestamp: "2026-12-09T09:59:00Z",
            isFromMe: false
        )
        store.applyCommittedSocketEvent(.newMessage(chatJid: keyA, message: preMsg))
        #expect(store.messagesBySessionKey[keyA]?.map(\.id) == ["m-before"])

        // Dispatch `/clear` and hold the HTTP receipt.
        let clearPending = PendingOutgoingMessage(
            id: "cid-clear-1",
            sessionKey: keyA,
            content: "/clear",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-09T10:00:00Z",
            createdAt: fixedNow,
            isSending: false
        )
        let clearTask = Task { await session.outboxCoordinator.enqueueOutgoing(clearPending) }
        await clearGate.waitUntilEntered()

        // After server processed `/clear`, another device sends a new message, queues a follow-up,
        // and starts a live streaming turn before our HTTP receipt returns.
        let postMsg = ChatMessage(
            id: "m-after",
            chatJid: keyA,
            sender: "user-a",
            senderName: "Alice",
            content: "new message after clear",
            timestamp: "2026-12-09T10:00:05Z",
            isFromMe: false
        )
        store.applyCommittedSocketEvent(.newMessage(chatJid: keyA, message: postMsg))
        let postFollowUp = QueuedFollowUp(
            id: "fu-after",
            chatJid: keyA,
            sender: "user-a",
            senderName: "Alice",
            content: "queued after clear",
            timestamp: "2026-12-09T10:00:06Z",
            deliveryStatus: "queued",
            deliveryMode: "queue"
        )
        store.applyCommittedSocketEvent(.followUpUpdate(chatJid: keyA, items: [postFollowUp], transition: nil))
        store.applyCommittedSocketEvent(.runStarted(chatJid: keyA, runId: "run-after"))
        store.applyCommittedSocketEvent(.streamEvent(
            chatJid: keyA,
            payload: StreamEventPayload(eventType: "text_delta", text: "Streaming reply", runId: "run-after")
        ))

        // Now release delayed `/clear` HTTP receipt.
        await clearGate.release()
        let ok = await clearTask.value
        #expect(ok)

        // Pre-clear message removed, post-clear message/follow-up/streaming turn preserved!
        #expect(store.messagesBySessionKey[keyA]?.map(\.id) == ["m-after"])
        #expect(store.followUpsBySessionKey[keyA]?.map(\.id) == ["fu-after"])
        #expect(store.reducerBySessionKey[keyA]?.isStreaming == true)
        #expect(store.reducerBySessionKey[keyA]?.partialText == "Streaming reply")
        #expect(store.activeRunIdBySessionKey[keyA] == "run-after")

        await session.closeAndWait(reason: .switchAccount)
    }

    @Test("D4-06: delayed /clear filters pre-clear follow-ups even when a pre-clear item was deleted mid-flight")
    func delayedClearFiltersPreClearFollowUpsEvenAfterPreClearDeletionMutation() async throws {
        let clearGate = FeaturesTestGate()
        let transport = AsyncStubHTTPTransport()
        transport.handler = { request in
            if request.httpMethod == "POST", request.url?.path == "/api/messages" {
                await clearGate.enterAndWait()
                return (200, #"{"cleared":true}"#)
            }
            return (200, "{}")
        }

        let (_, session, defaults, suite, root) = try makeEnvironmentAndSession(transport: transport)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = session.store
        store.selectedWorkspaceJid = wsJid
        store.selectedSessionId = "sA"

        // Two follow-ups exist before `/clear` is dispatched.
        let fu1 = QueuedFollowUp(
            id: "fu-pre-1", chatJid: keyA, sender: "user-a", senderName: "Alice",
            content: "pre 1", timestamp: "2026-12-09T09:58:00Z", deliveryStatus: "queued", deliveryMode: "queue"
        )
        let fu2 = QueuedFollowUp(
            id: "fu-pre-2", chatJid: keyA, sender: "user-a", senderName: "Alice",
            content: "pre 2", timestamp: "2026-12-09T09:59:00Z", deliveryStatus: "queued", deliveryMode: "queue"
        )
        store.followUpsBySessionKey[keyA] = [fu1, fu2]

        let clearPending = PendingOutgoingMessage(
            id: "cid-clear-fu", sessionKey: keyA, content: "/clear", attachments: [], mode: .queue,
            timestamp: "2026-12-09T10:00:00Z", createdAt: fixedNow, isSending: false
        )
        let clearTask = Task { await session.outboxCoordinator.enqueueOutgoing(clearPending) }
        await clearGate.waitUntilEntered()

        // Deleting fu-pre-1 bumps followUpMutationSeq while fu-pre-2 remains; a genuinely new
        // post-clear follow-up fu-post also arrives.
        store.applyCommittedSocketEvent(.messageDeleted(chatJid: keyA, messageId: "fu-pre-1"))
        let fuPost = QueuedFollowUp(
            id: "fu-post", chatJid: keyA, sender: "user-a", senderName: "Alice",
            content: "post clear", timestamp: "2026-12-09T10:00:05Z", deliveryStatus: "queued", deliveryMode: "queue"
        )
        store.applyCommittedSocketEvent(.followUpUpdate(chatJid: keyA, items: [fu2, fuPost], transition: nil))

        await clearGate.release()
        let ok = await clearTask.value
        #expect(ok)
        // Pre-clear fu-pre-2 MUST be filtered out while genuinely new fu-post survives!
        #expect(store.followUpsBySessionKey[keyA]?.map(\.id) == ["fu-post"])

        await session.closeAndWait(reason: .switchAccount)
    }

    @Test("D4-06: delayed /clear still resets pre-clear running turn even when late delta from pre-clear run arrives")
    func delayedClearClearsPreClearRunEvenWhenLateDeltaArrives() async throws {
        let clearGate = FeaturesTestGate()
        let transport = AsyncStubHTTPTransport()
        transport.handler = { request in
            if request.httpMethod == "POST", request.url?.path == "/api/messages" {
                await clearGate.enterAndWait()
                return (200, #"{"cleared":true}"#)
            }
            return (200, "{}")
        }

        let (_, session, defaults, suite, root) = try makeEnvironmentAndSession(transport: transport)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = session.store
        store.selectedWorkspaceJid = wsJid
        store.selectedSessionId = "sA"

        // Run A is ALREADY streaming BEFORE `/clear` is dispatched.
        store.applyCommittedSocketEvent(.runStarted(chatJid: keyA, runId: "run-pre"))
        store.applyCommittedSocketEvent(.streamEvent(
            chatJid: keyA,
            payload: StreamEventPayload(eventType: "text_delta", text: "Pre-clear ", runId: "run-pre")
        ))
        #expect(store.reducerBySessionKey[keyA]?.isStreaming == true)

        let clearPending = PendingOutgoingMessage(
            id: "cid-clear-run", sessionKey: keyA, content: "/clear", attachments: [], mode: .queue,
            timestamp: "2026-12-09T10:00:00Z", createdAt: fixedNow, isSending: false
        )
        let clearTask = Task { await session.outboxCoordinator.enqueueOutgoing(clearPending) }
        await clearGate.waitUntilEntered()

        // Late delta from the ALREADY-RUNNING pre-clear Run A arrives while `/clear` is in flight.
        store.applyCommittedSocketEvent(.streamEvent(
            chatJid: keyA,
            payload: StreamEventPayload(eventType: "text_delta", text: "late tail", runId: "run-pre")
        ))

        await clearGate.release()
        let ok = await clearTask.value
        #expect(ok)
        // Old pre-clear run must be cleared (NOT treated as a post-clear new run!).
        #expect(store.reducerBySessionKey[keyA]?.isStreaming != true)
        #expect(store.activeRunIdBySessionKey[keyA] == nil)

        await session.closeAndWait(reason: .switchAccount)
    }

    @Test("D4-03: agent_error carrying stale runId does not kill newer active streaming turn")
    func agentErrorWithStaleRunIdDoesNotKillNewerActiveRun() async throws {
        let transport = AsyncStubHTTPTransport()
        let (_, session, defaults, suite, root) = try makeEnvironmentAndSession(transport: transport)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = session.store

        store.applyCommittedSocketEvent(.runStarted(chatJid: keyA, runId: "run-A"))
        store.applyCommittedSocketEvent(.runStarted(chatJid: keyA, runId: "run-B"))
        store.applyCommittedSocketEvent(.streamEvent(
            chatJid: keyA,
            payload: StreamEventPayload(eventType: "text_delta", text: "Run B live", runId: "run-B")
        ))

        // Stale agent_error from run-A must be fenced and leave run-B untouched.
        store.applyCommittedSocketEvent(.agentError(chatJid: keyA, message: "run-A crashed", runId: "run-A"))

        #expect(store.activeRunIdBySessionKey[keyA] == "run-B")
        #expect(store.runnerStates[keyA] == "running")
        #expect(store.reducerBySessionKey[keyA]?.isStreaming == true)
        #expect(store.reducerBySessionKey[keyA]?.partialText == "Run B live")
        #expect(store.sharedData.systemRunFailures[keyA] != true)

        await session.closeAndWait(reason: .switchAccount)
    }

    @Test("D4-08: late duplicate run_started does not leave stuck running state after run finished")
    func lateDuplicateRunStartedDoesNotLeaveStuckRunningState() async throws {
        let transport = AsyncStubHTTPTransport()
        let (_, session, defaults, suite, root) = try makeEnvironmentAndSession(transport: transport)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = session.store

        store.applyCommittedSocketEvent(.runStarted(chatJid: keyA, runId: "run-1"))
        #expect(store.runnerStates[keyA] == "running")
        store.applyCommittedSocketEvent(.runFinished(chatJid: keyA, runId: "run-1"))
        #expect(store.runnerStates[keyA] == "idle")

        // Late duplicate run_started for already-started run-1 must NOT flip runnerStates back to "running".
        store.applyCommittedSocketEvent(.runStarted(chatJid: keyA, runId: "run-1"))
        #expect(store.runnerStates[keyA] == "idle")
        #expect(store.reducerBySessionKey[keyA]?.isStreaming != true)

        await session.closeAndWait(reason: .switchAccount)
    }

    @Test("D4-08: REST-first startRun still allows matching WS run_started to clear usageLimitWaits and set running")
    func restFirstStartRunAllowsMatchingSocketRunStartedToUpdateRunnerState() async throws {
        let transport = AsyncStubHTTPTransport()
        let (_, session, defaults, suite, root) = try makeEnvironmentAndSession(transport: transport)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = session.store
        store.runnerStates[keyA] = "idle"
        store.usageLimitWaits[keyA] = UsageLimitWait(
            chatJid: wsJid,
            agentId: "sA",
            resumeAt: "2027-01-01T12:00:00Z",
            waitCount: 1
        )

        // HTTP send receipt with disposition "started" registers run-rest-1 first.
        store.startRun(chatJid: keyA, runId: "run-rest-1")
        #expect(store.activeRunIdBySessionKey[keyA] == "run-rest-1")
        #expect(store.reducerBySessionKey[keyA]?.isStreaming == true)

        // Matching WS run_started for the same active run must clear usageLimitWaits and set runnerStates="running".
        store.applyCommittedSocketEvent(.runStarted(chatJid: keyA, runId: "run-rest-1"))
        #expect(store.usageLimitWaits[keyA] == nil)
        #expect(store.runnerStates[keyA] == "running")

        await session.closeAndWait(reason: .switchAccount)
    }

    @Test("D4-08: slow REST context usage does not overwrite newer WS context usage")
    func slowRESTContextUsageDoesNotOverwriteNewerWSContextUsage() async throws {
        let ctxGate = FeaturesTestGate()
        let transport = AsyncStubHTTPTransport()
        transport.handler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/hydrate") {
                return (404, #"{"error":"not found"}"#)
            }
            if path.hasSuffix("/context-usage") {
                await ctxGate.enterAndWait()
                return (200, #"{"usedTokens":100,"maxTokens":1000,"percent":10}"#)
            }
            if path.hasSuffix("/messages") {
                return (200, #"{"messages":[],"hasMore":false}"#)
            }
            if path.hasSuffix("/follow-ups") {
                return (200, #"{"items":[]}"#)
            }
            if path.hasSuffix("/model-selection") {
                return (200, #"{"options":[],"currentModel":null}"#)
            }
            return (200, "{}")
        }

        let (_, session, defaults, suite, root) = try makeEnvironmentAndSession(transport: transport)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = session.store

        let loadTask = Task {
            await store.loadSessionContent(workspaceJid: wsJid, sessionId: "sA", key: keyA)
        }
        await ctxGate.waitUntilEntered()

        // Newer WS context usage arrives while REST fetchContextUsage is still suspended.
        let newerWS = ContextUsage(usedTokens: 650, contextWindow: 1000, percentage: 65)
        store.applyCommittedSocketEvent(.contextUsage(chatJid: keyA, usage: newerWS))
        #expect(store.contextUsageBySessionKey[keyA]?.usedTokens == 650)

        await ctxGate.release()
        await loadTask.value

        // Slow REST response (100) must NOT overwrite newer WS value (650).
        #expect(store.contextUsageBySessionKey[keyA]?.usedTokens == 650)

        await session.closeAndWait(reason: .switchAccount)
    }

    @Test("D4-08: push deep link drops mismatched accountHash and routes matching accountHash")
    func pushDeepLinkWithMismatchedAccountHashIsDropped() async throws {
        let transport = AsyncStubHTTPTransport()
        transport.handler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/sessions") {
                return (200, #"{"sessions":[{"id":"sA","name":"Session A","status":"idle","createdAt":"2026-12-09T09:00:00Z"},{"id":"sB","name":"Session B","status":"idle","createdAt":"2026-12-09T09:01:00Z"}]}"#)
            }
            if path.hasSuffix("/hydrate") {
                return (200, #"{"messages":[],"hasMore":false,"followUps":[]}"#)
            }
            return (200, "{}")
        }

        let (env, session, defaults, suite, root) = try makeEnvironmentAndSession(
            transport: transport,
            serverURL: "https://sync.example",
            userId: "user-a",
            username: "alice"
        )
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        let scene = env.makeSceneSession(isMainWindow: true)
        scene.updatePhase(.active)
        await scene.selectSession(workspaceJid: wsJid, sessionId: "sA", loadContent: false)

        let wrongHash = APNsIdentityHashing.accountHash(normalizedServerURL: "https://sync.example", userId: "user-other")
        await env.handlePushDeepLink(
            PushDeepLinkTarget(workspaceJid: wsJid, sessionId: "sB", workItemId: nil, accountHash: wrongHash)
        )
        #expect(scene.selectedSessionId == "sA")

        let matchingHash = APNsIdentityHashing.accountHash(normalizedServerURL: "https://sync.example", userId: "user-a")
        await env.handlePushDeepLink(
            PushDeepLinkTarget(workspaceJid: wsJid, sessionId: "sB", workItemId: nil, accountHash: matchingHash)
        )
        #expect(scene.selectedSessionId == "sB")

        await session.closeAndWait(reason: .switchAccount)
    }

    @Test("D4-08: concurrent silent pushes merge lastSyncRev monotonically without regression")
    func concurrentSilentPushCommitsMonotonicMaxSyncRev() async throws {
        let slowGate = FeaturesTestGate()
        let callCounter = LockedBox(0)
        let transport = AsyncStubHTTPTransport()
        transport.handler = { request in
            let path = request.url?.path ?? ""
            if path == "/api/groups" {
                let n = callCounter.withLock { count -> Int in
                    count += 1
                    return count
                }
                if n == 1 {
                    await slowGate.enterAndWait()
                }
                return (200, #"{"groups":{"web:w1":{"name":"Main","folder":"w1","is_home":true}},"sessions_by_group":{"web:w1":[]}}"#)
            }
            if path.hasSuffix("/sessions") {
                return (200, #"{"sessions":[]}"#)
            }
            if path == "/api/automations" {
                return (200, #"{"automations":[]}"#)
            }
            if path == "/api/work-items" {
                return (200, #"{"items":[]}"#)
            }
            if path == "/api/inbox/pending-questions" {
                return (200, #"{"questions":[]}"#)
            }
            if path.hasSuffix("/messages") {
                return (200, #"{"messages":[],"hasMore":false}"#)
            }
            if path.hasSuffix("/follow-ups") {
                return (200, #"{"items":[]}"#)
            }
            return (200, "{}")
        }

        let (env, session, defaults, suite, root) = try makeEnvironmentAndSession(
            transport: transport,
            serverURL: "https://sync.example",
            userId: "user-a",
            username: "alice"
        )
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let accountHash = APNsIdentityHashing.accountHash(normalizedServerURL: "https://sync.example", userId: "user-a")
        let snapshotStore = HCSystemSnapshotStore(directory: root.appendingPathComponent("snapshots"))

        // Start slower silent push rev=10, park it mid-fetch.
        let slowTask = Task {
            await env.handleSilentPushSignal(
                HCSilentPushSignal(kind: "widgets", accountHash: accountHash, syncRev: 10),
                snapshotStoreProvider: { snapshotStore },
                reloadWidgetKinds: { _ in }
            )
        }
        await slowGate.waitUntilEntered()

        // Simulate a faster concurrent silent push rev=12 committing before rev=10 finishes.
        env.commitSilentPushSyncRev(12, for: accountHash)
        #expect(env.lastCommittedSilentPushSyncRev(for: accountHash) == 12)

        // Release slow push rev=10 -> must see newer committed rev 12, return .noData, and NOT regress.
        await slowGate.release()
        let slowOutcome = await slowTask.value
        #expect(slowOutcome == .noData)
        #expect(env.lastCommittedSilentPushSyncRev(for: accountHash) == 12)

        // Direct monotonic commit check: committing a lower rev never regresses lastSyncRev.
        env.commitSilentPushSyncRev(9, for: accountHash)
        #expect(env.lastCommittedSilentPushSyncRev(for: accountHash) == 12)

        // A newer rev=13 still fetches fresh and advances lastSyncRev to 13.
        let nextOutcome = await env.handleSilentPushSignal(
            HCSilentPushSignal(kind: "widgets", accountHash: accountHash, syncRev: 13),
            snapshotStoreProvider: { snapshotStore },
            reloadWidgetKinds: { _ in }
        )
        #expect(nextOutcome == .newData)
        #expect(env.lastCommittedSilentPushSyncRev(for: accountHash) == 13)

        await session.closeAndWait(reason: .switchAccount)
    }

    @Test("D4-08: cancelled resync entering AppStoreSyncExecutor does not abort replacement resync buffer")
    func cancelledResyncLateEnteringExecutorDoesNotAbortActiveReplacementResyncBuffer() async throws {
        let activeGate = FeaturesTestGate()
        let transport = AsyncStubHTTPTransport()
        transport.handler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/messages") {
                await activeGate.enterAndWait()
                return (200, #"{"messages":[],"hasMore":false}"#)
            }
            if path == "/api/groups" {
                return (200, #"{"groups":{"web:w1":{"name":"Main","folder":"w1","is_home":true}},"sessions_by_group":{"web:w1":[]}}"#)
            }
            if path.hasSuffix("/follow-ups") {
                return (200, #"{"items":[]}"#)
            }
            if path.hasSuffix("/context-usage") {
                return (200, #"{"usedTokens":0,"maxTokens":1000,"percent":0}"#)
            }
            return (200, "{}")
        }

        let (_, session, defaults, suite, root) = try makeEnvironmentAndSession(transport: transport)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }
        let store = session.store
        let router = store.activeEventRouter
        router.beginResyncBuffering(targetCursor: 20, targetStreamId: "s-1")
        let bufferedMsg = ChatMessage(
            id: "m-buf",
            chatJid: keyA,
            sender: "user-a",
            senderName: "Alice",
            content: "buffered",
            timestamp: "2026-12-09T10:00:00Z",
            isFromMe: false
        )
        _ = try await router.route(frame: SequencedSocketFrame(seq: 21, streamId: "s-1", event: .newMessage(chatJid: keyA, message: bufferedMsg)))
        let genBefore = router.resyncGeneration

        // Start a real active resync and hold it in flight.
        let activeResync = session.mountedSyncCoordinator.handle(.sequenceGap, visibleSessionKeys: [keyA])
        await activeGate.waitUntilEntered()
        #expect(session.mountedSyncCoordinator.isResyncInFlight)

        // Simulate a stale cancelled resync task calling AppStoreSyncExecutor.resync late.
        let staleExecutor = AppStoreSyncExecutor(store: store)
        let staleTask = Task { @MainActor in
            await staleExecutor.resync(domains: [.messages], visibleSessionKeys: [keyA], resumeID: UUID())
        }
        staleTask.cancel()
        await staleTask.value

        // Active resync's buffer and generation MUST remain intact!
        #expect(router.isBufferingForResync)
        #expect(router.resyncGeneration == genBefore)
        #expect(router.bufferedFrameCount == 1)

        await activeGate.release()
        await activeResync?.value
        await session.closeAndWait(reason: .switchAccount)
    }
}
