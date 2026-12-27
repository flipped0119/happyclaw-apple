import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

@Suite("Committed socket events and post-completion sync")
@MainActor
struct SocketEventProjectorTests {
    private let key = "web:main#agent:visible"

    private func makeStore(transport: StubHTTPTransport? = nil, now: (@Sendable () -> Date)? = nil) throws -> AppStore {
        let defaults = try #require(TestDefaults.suite(named: "socket-projector-\(UUID().uuidString)"))
        let store = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport, now: now, autoRestore: false, enableWebSocket: false,
            enableMessageDiskCache: false, persistsSessionState: false
        )
        store.selectedWorkspaceJid = "web:main"
        store.selectedSessionId = "visible"
        if transport != nil {
            let url = try #require(URL(string: "https://example.invalid"))
            store.apiClient = store.makeAPIClient(baseURL: url, sessionToken: "test", enableResponseCache: false)
        }
        store.completionSyncDelays = [.zero, .zero]
        return store
    }

    private func reply(_ id: String, run: String = "r", kind: String = "sdk_final") -> ChatMessage {
        ChatMessage(
            id: id, chatJid: key, sender: "assistant", senderName: "HappyClaw", content: "answer",
            timestamp: "2026-12-01T12:00:00Z", isFromMe: true, deliveryRunId: run, sourceKind: kind
        )
    }

    private func stream(_ projector: SocketEventProjector, in session: String, run: String = "r") {
        projector.applyCommittedSocketEvent(.runStarted(chatJid: session, runId: run))
        projector.applyCommittedSocketEvent(.streamEvent(
            chatJid: session, payload: StreamEventPayload(eventType: "text_delta", text: "draft", runId: run)
        ))
    }

    @Test func terminalMessageCarriesStepsAndCancelsRetry() async throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        projector.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "r"))
        projector.applyCommittedSocketEvent(.streamEvent(
            chatJid: key, payload: StreamEventPayload(eventType: "tool_use_start", toolUseId: "t", toolName: "Read")
        ))
        let steps = try #require(store.reducerBySessionKey[key]?.steps)
        #expect(!steps.isEmpty)
        let retry = store.taskScope.spawn {}
        store.postCompletionRetryTasksBySessionKey[key] = retry
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: reply("final")))
        #expect(store.messagesBySessionKey[key]?.last?.steps == steps)
        #expect(store.completedReplyGenerationBySessionKey[key] == 1)
        #expect(store.runnerStates[key] == "idle")
        #expect(store.activeRunIdBySessionKey[key] == nil)
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)
        #expect(store.postCompletionRetryTasksBySessionKey[key] == nil)
        #expect(retry.isCancelled)
        await retry.value
    }

    @Test func unrelatedRepliesLeaveActiveRunAlone() throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        stream(projector, in: key)
        for message in [reply("scheduled", kind: "scheduled_task_result"), reply("old", run: "old")] {
            projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: message))
            #expect(store.activeRunIdBySessionKey[key] == "r")
            #expect(store.runnerStates[key] == "running")
            #expect(store.reducerBySessionKey[key]?.partialText == "draft")
            #expect(store.messagesBySessionKey[key]?.last?.id == message.id)
        }
        #expect(store.completedReplyGenerationBySessionKey[key] == 2)
    }

    @Test func interruptionFreezesLateDeltas() throws {
        let store = try makeStore()
        defer { store.cancelInterruptFallback(for: key) }
        let projector = SocketEventProjector(store: store)
        stream(projector, in: key)
        projector.applyCommittedSocketEvent(.streamEvent(
            chatJid: key, payload: StreamEventPayload(eventType: "status", statusText: "interrupted")
        ))
        projector.applyCommittedSocketEvent(.streamEvent(
            chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "late")
        ))
        #expect(store.runnerStates[key] == "idle")
        #expect(store.reducerBySessionKey[key]?.isInterrupted == true)
        #expect(store.reducerBySessionKey[key]?.partialText == "draft")
    }

    @Test func snapshotRestoresOnlyCurrentRun() throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        let snapshot = StreamSnapshotPayload(partialText: "restored")
        projector.applyCommittedSocketEvent(.streamSnapshot(chatJid: key, runId: nil, snapshot: snapshot))
        #expect(store.reducerBySessionKey[key] == nil)
        projector.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "r"))
        projector.applyCommittedSocketEvent(.streamSnapshot(chatJid: key, runId: "old", snapshot: snapshot))
        #expect(store.reducerBySessionKey[key]?.partialText == "")
        projector.applyCommittedSocketEvent(.streamSnapshot(chatJid: key, runId: "r", snapshot: snapshot))
        #expect(store.reducerBySessionKey[key]?.partialText == "restored")
    }

    @Test func deletionRemovesQueueAndPreventsResurrection() throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        let message = reply("gone")
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: message))
        store.followUpsBySessionKey[key] = [
            QueuedFollowUp(id: "gone", chatJid: key, sender: "u", senderName: "User", content: "queued", timestamp: "01")
        ]
        projector.applyCommittedSocketEvent(.messageDeleted(chatJid: key, messageId: message.id))
        #expect(store.sharedData.threadLedger.isTombstoned(message.id, for: key))
        #expect(store.followUpsBySessionKey[key]?.isEmpty == true)
        #expect(store.messagesBySessionKey[key]?.isEmpty == true)
        #expect(store.recentWebSocketMessageIdsBySessionKey[key]?.isEmpty == true)
        #expect(store.serverConfirmedSessions.contains(key))
        let rows = projector.reconcileLatestMessagesPage(fresh: [message], hasMore: false, for: key)
        #expect(rows.isEmpty)
    }

    @Test func failedReplyTransfersErrorToPersistedID() throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        stream(projector, in: key)
        projector.applyCommittedSocketEvent(.agentError(chatJid: key, message: "failed"))
        #expect(store.messagesBySessionKey[key]?.last?.id == "reply-r")
        #expect(store.messagesBySessionKey[key]?.last?.content == "draft")
        #expect(store.interruptedReplyErrors["reply-r"] == "failed")
        #expect(store.chatError == "failed")
        #expect(store.runnerStates[key] == "idle")
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: reply("persisted")))
        #expect(store.interruptedReplyErrors["reply-r"] == nil)
        #expect(store.interruptedReplyErrors["persisted"] == "failed")
    }

    @Test func consecutiveStartsPreservePreviousDraft() throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        stream(projector, in: key)
        projector.startRun(chatJid: key, runId: "next")
        #expect(store.messagesBySessionKey[key]?.last?.content == "draft")
        #expect(store.syntheticReplyIdBySessionKey[key] == "reply-r")
        #expect(store.activeRunIdBySessionKey[key] == "next")
        #expect(store.reducerBySessionKey[key]?.partialText == "")
    }

    @Test func idleSnapshotPromotesAllDraftsButBoundsSyncs() async throws {
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in (200, #"{"messages":[],"items":[]}"#) }
        let store = try makeStore(transport: transport)
        store.completionSyncDelays = []
        let projector = SocketEventProjector(store: store)
        let background = ["a", "b", "c", "d", "e"].map { "web:main#agent:\($0)" }
        for session in [key] + background { stream(projector, in: session) }
        projector.applyCommittedSocketEvent(.activeRunSnapshot(runs: [], queuedChatJids: []))
        let retries = store.postCompletionRetryTasksBySessionKey
        #expect(Set(retries.keys) == Set([key] + Array(background.prefix(3))))
        #expect(store.socketSyncTasks.count == 4)
        for session in [key] + background {
            #expect(store.messagesBySessionKey[session]?.last?.content == "draft")
            #expect(store.reducerBySessionKey[session]?.isStreaming == false)
        }
        for task in retries.values { await task.value }
        #expect(store.socketSyncTasks.isEmpty)
    }

    @Test("A persisted reply ends polling on the pass where it appears", arguments: [1, 2])
    func settlesOnPersistence(pass: Int) async throws {
        let transport = StubHTTPTransport()
        let counts = LockedBox<[String: Int]>([:])
        transport.statusBodyHandler = { request in
            let endpoint = request.url?.lastPathComponent ?? ""
            let count = counts.withLock { values in
                values[endpoint, default: 0] += 1
                return values[endpoint, default: 0]
            }
            switch endpoint {
            case "messages" where count >= pass:
                return (200, #"{"messages":[{"id":"saved","chat_jid":"web:main#agent:visible","sender":"assistant","content":"answer","is_from_me":true,"source_kind":"sdk_final"}],"hasMore":false}"#)
            case "messages": return (200, #"{"messages":[],"hasMore":false}"#)
            case "follow-ups": return (200, #"{"items":[]}"#)
            case "context-usage": return (200, #"{"usedTokens":42}"#)
            default: return (404, "{}")
            }
        }
        let store = try makeStore(transport: transport)
        let projector = SocketEventProjector(store: store)
        projector.schedulePostCompletionSync(for: key)
        let retryTask = try #require(store.postCompletionRetryTasksBySessionKey[key])
        await retryTask.value
        #expect(counts.value["messages"] == pass)
        #expect(counts.value["follow-ups"] == pass)
        #expect(counts.value["context-usage"] == 1)
        #expect(store.messagesBySessionKey[key]?.last?.id == "saved")
        #expect(store.contextUsageBySessionKey[key]?.usedTokens == 42)
        #expect(store.postCompletionRetryTasksBySessionKey[key] == nil)
        #expect(store.socketSyncTasks.isEmpty)
    }

    @Test func racingTerminalFrameCancelsOnlyRetries() async throws {
        let transport = StubHTTPTransport()
        let store = try makeStore(transport: transport)
        let projector = SocketEventProjector(store: store)
        stream(projector, in: key)
        let frame = HappyClawSocketEvent.newMessage(chatJid: key, message: reply("live"))
        let deliver: @MainActor @Sendable () -> Void = { [weak store] in
            guard let store else { return }
            SocketEventProjector(store: store).applyCommittedSocketEvent(frame)
        }
        let fetches = LockedBox(0)
        transport.statusBodyHandler = { request in
            switch request.url?.lastPathComponent {
            case "messages":
                fetches.withLock { $0 += 1 }
                // The ticket is already minted and Pass 0 cannot apply any response before this frame.
                await deliver()
                return (200, #"{"messages":[],"hasMore":false}"#)
            case "follow-ups": return (200, #"{"items":[{"id":"queued","content":"next","delivery_status":"queued"}]}"#)
            case "context-usage": return (200, #"{"usedTokens":123}"#)
            default: return (404, "{}")
            }
        }
        projector.schedulePostCompletionSync(for: key)
        let passZero = try #require(store.socketSyncTasks.values.first)
        let retryTask = try #require(store.postCompletionRetryTasksBySessionKey[key])
        await passZero.value
        await retryTask.value
        #expect(retryTask.isCancelled)
        #expect(!passZero.isCancelled)
        #expect(fetches.value == 1)
        #expect(store.postCompletionRetryTasksBySessionKey[key] == nil)
        #expect(store.messagesBySessionKey[key]?.last?.id == "live")
        #expect(store.followUpsBySessionKey[key]?.first?.id == "queued")
        #expect(store.contextUsageBySessionKey[key]?.usedTokens == 123)
        #expect(store.socketSyncTasks.isEmpty)
    }

    @Test func mismatchedSessionEchoNeverAcknowledgesOtherSessionsOutbox() throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        let sessionA = "web:main#agent:session-a"
        let sessionB = "web:main#agent:session-b"
        let pending = PendingOutgoingMessage(
            id: "cid-shared",
            sessionKey: sessionA,
            content: "hello from A",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-01T12:00:00Z",
            createdAt: Date(timeIntervalSince1970: 1_764_590_400),
            isSending: false
        )
        store.pendingOutgoing[pending.id] = pending

        let foreignEcho = ChatMessage(
            id: "srv-b-1",
            chatJid: sessionB,
            sender: "u1",
            senderName: "User",
            content: "hello from B",
            timestamp: "2026-12-01T12:00:01Z",
            isFromMe: false,
            clientMessageId: pending.id
        )
        projector.reconcileIncomingMessage(foreignEcho, in: sessionB)
        #expect(store.pendingOutgoing[pending.id]?.sessionKey == sessionA)

        // Envelope routed to sessionB while embedded message claims sessionA must also be rejected.
        let spoofedEnvelopeEcho = ChatMessage(
            id: "srv-b-2",
            chatJid: sessionA,
            sender: "u1",
            senderName: "User",
            content: "spoofed",
            timestamp: "2026-12-01T12:00:02Z",
            isFromMe: false,
            clientMessageId: pending.id
        )
        projector.reconcileIncomingMessage(spoofedEnvelopeEcho, in: sessionB)
        #expect(store.pendingOutgoing[pending.id]?.sessionKey == sessionA)
    }

    @Test("Stale REST follow-ups & messages responses never undo a newer WS follow-up transition", arguments: [true, false])
    func staleFollowUpRestResponseDoesNotOverwriteNewerSocketUpdate(emptyMessagesPage: Bool) async throws {
        let transport = StubHTTPTransport()
        let store = try makeStore(transport: transport)
        store.completionSyncDelays = []
        let projector = SocketEventProjector(store: store)

        let existing = ChatMessage(
            id: "fu-1",
            chatJid: key,
            sender: "u1",
            senderName: "User",
            content: "old queued text",
            timestamp: "2026-12-01T12:00:00Z",
            isFromMe: false,
            deliveryStatus: "queued"
        )
        store.messagesBySessionKey[key] = [existing]
        store.followUpsBySessionKey[key] = [
            QueuedFollowUp(id: "fu-1", chatJid: key, sender: "u1", senderName: "User", content: "old queued text", timestamp: "2026-12-01T12:00:00Z", deliveryStatus: "queued")
        ]

        let deliverNewerSocketUpdate: @MainActor @Sendable () -> Void = { [weak store] in
            guard let store else { return }
            let transition = FollowUpTransition(id: "fu-1", deliveryStatus: "released", deliveryRunId: "run-2", deliveryUpdatedAt: "2026-12-01T12:00:05Z")
            SocketEventProjector(store: store).applyCommittedSocketEvent(.followUpUpdate(chatJid: key, items: [], transition: transition))
        }

        let staleMessagesBody = emptyMessagesPage
            ? #"{"messages":[],"hasMore":false}"#
            : #"{"messages":[{"id":"fu-1","chat_jid":"web:main#agent:visible","sender":"u1","sender_name":"User","content":"old queued text","timestamp":"2026-12-01T12:00:00Z","is_from_me":false,"delivery_status":"queued"}],"hasMore":false}"#

        transport.statusBodyHandler = { request in
            switch request.url?.lastPathComponent {
            case "messages":
                await deliverNewerSocketUpdate()
                return (200, staleMessagesBody)
            case "follow-ups":
                return (200, #"{"items":[{"id":"fu-1","content":"old queued text","delivery_status":"queued"}]}"#)
            case "context-usage":
                return (200, #"{"usedTokens":99}"#)
            default:
                return (404, "{}")
            }
        }

        projector.schedulePostCompletionSync(for: key)
        let passZero = try #require(store.socketSyncTasks.values.first)
        let retryTask = try #require(store.postCompletionRetryTasksBySessionKey[key])
        await passZero.value
        await retryTask.value

        #expect(store.followUpsBySessionKey[key]?.isEmpty == true)
        #expect(store.messagesBySessionKey[key]?.first(where: { $0.id == "fu-1" })?.deliveryStatus == "released")
    }

    @Test func agentStatusUpdatesWorkspaceSessionsAndPagingPreservesSourceKind() throws {
        let fixedDate = Date(timeIntervalSince1970: 1_767_000_000)
        let store = try makeStore(now: { fixedDate })
        let projector = SocketEventProjector(store: store)
        let wsJid = "web:main"

        // 1. Insert new work_item session via agent_status with sourceKindPatch = .set("work_item")
        projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid,
            agentId: "worker-1",
            status: "running",
            name: "Worker One",
            kind: "conversation",
            sourceKindPatch: .set("work_item")
        )))
        let inserted = try #require(store.sessionsByWorkspace[wsJid]?.first(where: { $0.id == "worker-1" }))
        #expect(inserted.sourceKind == "work_item")
        #expect(inserted.status == "running")
        #expect(inserted.createdAt == HCISO8601.plain.string(from: fixedDate))

        // 2. REST refresh omitting source_kind preserves work_item via SessionPagingCoordinator
        let refreshedWithoutSourceKind = SessionInfo(
            id: "worker-1",
            name: "Worker One Renamed",
            kind: "conversation",
            status: "idle",
            createdAt: "2026-12-28T00:00:00Z"
        )
        SessionPagingCoordinator.applyRefreshedSessionHead(
            store: store,
            workspaceJid: wsJid,
            head: [refreshedWithoutSourceKind],
            state: nil
        )
        let preserved = try #require(store.sessionsByWorkspace[wsJid]?.first(where: { $0.id == "worker-1" }))
        #expect(preserved.name == "Worker One Renamed")
        #expect(preserved.sourceKind == "work_item")

        // 3. Explicit source_kind from REST overrides previously preserved sourceKind
        SessionPagingCoordinator.applySessionWindow(
            store: store,
            workspaceJid: wsJid,
            sessions: [refreshedWithoutSourceKind.withSourceKind("team_router")],
            state: nil
        )
        #expect(store.sessionsByWorkspace[wsJid]?.first?.sourceKind == "team_router")

        // 4. Clearing sourceKind and removing via __removed__
        projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid,
            agentId: "worker-1",
            status: "idle",
            sourceKindPatch: .clear
        )))
        #expect(store.sessionsByWorkspace[wsJid]?.first?.sourceKind == nil)

        projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid,
            agentId: "worker-1",
            status: "idle",
            resultSummary: "__removed__"
        )))
        #expect(store.sessionsByWorkspace[wsJid]?.isEmpty == true)
    }
}
