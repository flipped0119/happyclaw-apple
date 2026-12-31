import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

@Suite("Committed socket events and post-completion sync")
@MainActor
struct SocketEventProjectorTests {
    let key = "web:main#agent:visible"

    func makeStore(transport: StubHTTPTransport? = nil, now: (@Sendable () -> Date)? = nil) throws -> AppStore {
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

    @Test func workItemReportSharingClientIdPreservesPendingOutboxAndLocalRow() throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        let sharedClientId = "cid-shared-1"
        let pending = PendingOutgoingMessage(
            id: sharedClientId,
            sessionKey: key,
            content: "my user prompt",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-28T00:00:00Z",
            createdAt: Date(timeIntervalSince1970: 1_767_000_000),
            isSending: true,
            hasDispatched: true
        )
        store.pendingOutgoing[sharedClientId] = pending
        let localRow = ChatMessage(
            id: "local-\(sharedClientId)",
            chatJid: key,
            sender: "u1",
            senderName: "Me",
            content: "my user prompt",
            timestamp: "2026-12-28T00:00:00Z",
            isFromMe: false,
            clientMessageId: sharedClientId
        )
        store.messagesBySessionKey[key] = [localRow]

        let report = ChatMessage(
            id: "srv-report-1",
            chatJid: key,
            sender: "worker",
            senderName: "代码研发",
            content: "<work_report item=\"#40\" state=\"ready\"/>\nAll checks passed",
            timestamp: "2026-12-28T00:00:01Z",
            isFromMe: false,
            clientMessageId: sharedClientId,
            sourceKind: "work_item_input"
        )
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: report))

        // Both the local optimistic user row and the report row must survive, and outbox must stay intact.
        #expect(store.pendingOutgoing[sharedClientId] != nil)
        #expect(store.pendingOutgoing[sharedClientId]?.hiddenByTextEcho == false)
        let ids = store.messagesBySessionKey[key]?.map(\.id) ?? []
        #expect(ids.contains("local-\(sharedClientId)"))
        #expect(ids.contains("srv-report-1"))

        // An untagged report whose content happens to match the pending message must not hide it either.
        let untaggedReport = ChatMessage(
            id: "srv-report-2",
            chatJid: key,
            sender: "u1",
            senderName: "代码研发",
            content: "my user prompt",
            timestamp: "2026-12-28T00:00:02Z",
            isFromMe: false,
            sourceKind: "work_item_input"
        )
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: untaggedReport))
        #expect(store.pendingOutgoing[sharedClientId]?.hiddenByTextEcho == false)

        // Reverse order: a persisted report with a `local-` server ID and matching clientMessageId
        // must not be overwritten when a genuine outgoing echo arrives later.
        let reverseClientId = "cid-reverse-1"
        let localPrefixedReport = ChatMessage(
            id: "local-report-reverse",
            chatJid: key,
            sender: "worker",
            senderName: "代码研发",
            content: "<work_report state=\"ready\"/>\nReport body",
            timestamp: "2026-12-28T00:00:03Z",
            isFromMe: false,
            clientMessageId: reverseClientId,
            sourceKind: "work_item_input"
        )
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: localPrefixedReport))
        let genuineEcho = ChatMessage(
            id: "srv-user-reverse",
            chatJid: key,
            sender: "u1",
            senderName: "Me",
            content: "genuine user text",
            timestamp: "2026-12-28T00:00:04Z",
            isFromMe: false,
            clientMessageId: reverseClientId
        )
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: genuineEcho))
        let reverseIds = store.messagesBySessionKey[key]?.map(\.id) ?? []
        #expect(reverseIds.contains("local-report-reverse"))
        #expect(reverseIds.contains("srv-user-reverse"))
    }
}

extension SocketEventProjectorTests {
    @Test func missingDeliveryRunIdPreservesNextRunAndDeltas() throws {
        for missing: String? in [nil, "", " \n"] {
            let store = try makeStore()
            let projector = SocketEventProjector(store: store)
            projector.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
            stream(projector, in: key, run: "run-2")
            #expect(store.startedRunIdsBySessionKey[key]?.contains("run-2") == true)
            let late = reply("late").with {
                $0.deliveryRunId = missing
                $0.turnId = "run-2" // A turn ID is a separate namespace.
            }
            projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: late))
            #expect(store.messagesBySessionKey[key]?.last?.id == "late")
            #expect(store.activeRunIdBySessionKey[key] == "run-2")
            #expect(store.runnerStates[key] == "running")
            #expect(store.reducerBySessionKey[key]?.partialText == "draft")
            projector.applyCommittedSocketEvent(.streamEvent(
                chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: " more", runId: "run-2")
            ))
            #expect(store.reducerBySessionKey[key]?.partialText == "draft more")
            #expect(store.reducerBySessionKey[key]?.isStreaming == true)
            projector.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-2"))
            let finished = try #require(store.messagesBySessionKey[key])
            #expect(finished.map(\.id) == ["late", "reply-run-2"])
            #expect(finished.first?.deliveryRunId == nil)
            #expect(finished.first?.content == late.content)
            #expect(finished.last?.deliveryRunId == "run-2")
            #expect(finished.last?.content == "draft more")
            let current = reply("current", run: "run-2").with { $0.content = "final answer" }
            projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: current))
            let settled = try #require(store.messagesBySessionKey[key])
            #expect(settled.map(\.id) == ["late", "current"])
            #expect(settled.first == finished.first)
            #expect(settled.last?.content == current.content)
            #expect(store.syntheticReplyIdBySessionKey[key] == nil)
            #expect(store.activeRunIdBySessionKey[key] == nil)
            #expect(store.runnerStates[key] == "idle")
            #expect(store.reducerBySessionKey[key]?.partialText == "")
        }
    }

    @Test func finishedRunWithoutPersistedReplyBlocksLateUntaggedFromSettlingNextRun() throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        projector.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        projector.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-1"))
        stream(projector, in: key, run: "run-2")
        let late = reply("late-run-1").with { $0.deliveryRunId = nil }
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: late))
        #expect(store.activeRunIdBySessionKey[key] == "run-2")
        #expect(store.runnerStates[key] == "running")
        #expect(store.reducerBySessionKey[key]?.isStreaming == true)
        #expect(store.reducerBySessionKey[key]?.partialText == "draft")
        let current = reply("current-run-2").with { $0.deliveryRunId = nil; $0.content = "final run 2" }
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: current))
        #expect(store.activeRunIdBySessionKey[key] == nil)
        #expect(store.runnerStates[key] == "idle")
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["late-run-1", "current-run-2"])
    }

    @Test func singleRunUntaggedTerminalStillSettlesActiveRunAndIgnoresLateRunFinished() throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        stream(projector, in: key, run: "run-1")
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: reply("m1").with { $0.deliveryRunId = nil }))
        #expect(store.activeRunIdBySessionKey[key] == nil)
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)
        projector.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-1"))
        stream(projector, in: key, run: "run-2")
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: reply("m2").with { $0.deliveryRunId = nil }))
        #expect(store.activeRunIdBySessionKey[key] == nil)
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)
    }

    @Test(arguments: [false, true])
    func emptyFetchAfterSyntheticlessRunPreservesProtectionForNextRun(viaIdleSnapshot: Bool) throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        projector.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        if viaIdleSnapshot {
            projector.applyCommittedSocketEvent(.activeRunSnapshot(runs: [], queuedChatJids: []))
        } else {
            projector.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-1"))
        }
        projector.reconcileLatestMessagesPage(fresh: [], hasMore: false, for: key)
        stream(projector, in: key, run: "run-2")
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: reply("late-1").with { $0.deliveryRunId = nil }))
        #expect(store.activeRunIdBySessionKey[key] == "run-2")
        #expect(store.reducerBySessionKey[key]?.isStreaming == true)
        #expect(store.reducerBySessionKey[key]?.partialText == "draft")
    }

    @Test func unconfirmedHistoryAndTombstonesDoNotConsumeUnsettledPriorRun() throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        projector.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        projector.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-1"))
        // Initial unconfirmed history load returns an older untagged reply, not run-1's reply.
        let older = reply("old-hist").with { $0.deliveryRunId = nil; $0.timestamp = "2026-11-01T00:00:00Z" }
        projector.reconcileLatestMessagesPage(fresh: [older], hasMore: false, for: key)
        // A tombstoned row in a subsequent confirmed page must also not consume run-1.
        projector.applyCommittedSocketEvent(.messageDeleted(chatJid: key, messageId: "tomb-1"))
        let tombstoned = reply("tomb-1").with { $0.deliveryRunId = nil; $0.timestamp = "2026-12-02T00:00:00Z" }
        projector.reconcileLatestMessagesPage(fresh: [older, tombstoned], hasMore: false, for: key)
        stream(projector, in: key, run: "run-2")
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: reply("late-1").with { $0.deliveryRunId = nil }))
        #expect(store.activeRunIdBySessionKey[key] == "run-2")
        #expect(store.reducerBySessionKey[key]?.isStreaming == true)
    }

    @Test func untaggedActiveStreamHonorsUnsettledPriorRunFence() throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        projector.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        projector.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-1"))
        projector.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: nil))
        projector.applyCommittedSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "draft-2")))
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: reply("late-1").with { $0.deliveryRunId = nil }))
        #expect(store.reducerBySessionKey[key]?.isStreaming == true)
        #expect(store.reducerBySessionKey[key]?.partialText == "draft-2")
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: reply("final-2").with { $0.deliveryRunId = nil }))
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)
    }

    @Test(arguments: ["finish", "supersede", "idleSnapshot"])
    func restConfirmedTaggedRunDoesNotLeaveStaleUnsettledToken(transition: String) throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        projector.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        projector.reconcileLatestMessagesPage(fresh: [reply("rest-1", run: "run-1")], hasMore: false, for: key)
        switch transition {
        case "finish": projector.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-1"))
        case "idleSnapshot": projector.applyCommittedSocketEvent(.activeRunSnapshot(runs: [], queuedChatJids: []))
        default: break
        }
        stream(projector, in: key, run: "run-2")
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: reply("final-2").with { $0.deliveryRunId = nil }))
        #expect(store.activeRunIdBySessionKey[key] == nil)
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)
    }

    @Test(arguments: [false, true])
    func paddedRunIdsStreamAndSettleAcrossSnapshotsAndBatches(reconnect: Bool) throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        stream(projector, in: key, run: " r ")
        #expect(store.activeRunIdBySessionKey[key] == "r")
        #expect(store.reducerBySessionKey[key]?.partialText == "draft")
        if reconnect {
            projector.applyCommittedSocketEvent(.activeRunSnapshot(
                runs: [ActiveRunEntry(chatJid: key, runId: " r\n")], queuedChatJids: []
            ))
            projector.applyCommittedSocketEvent(.streamSnapshot(
                chatJid: key, runId: "\tr ", snapshot: StreamSnapshotPayload(partialText: "draft restored")
            ))
        }
        let delta = StreamEventPayload(eventType: "text_delta", text: " more", runId: " r ")
        let batch = LiveTurnStreamBatch(sessionKey: key, events: [delta])
        store.eventRouterDidEmitStreamBatch(batch)
        let expected = reconnect ? "draft restored more" : "draft more"
        #expect(store.reducerBySessionKey[key]?.partialText == expected)
        #expect(store.startedRunIdsBySessionKey[key] == ["r"])
        #expect(store.sharedData.reducerOwnerRunIdBySessionKey[key] == "r")
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: reply("final", run: " r ")))
        #expect(store.runnerStates[key] == "idle")
        #expect(store.activeRunIdBySessionKey[key] == nil)
        #expect(store.messagesBySessionKey[key]?.last?.deliveryRunId == "r")
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)
        store.eventRouterDidEmitStreamBatch(batch)
        #expect(store.reducerBySessionKey[key]?.partialText == "")
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)
    }

    @Test func paddedRunFinishProducesCanonicalSyntheticId() throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        stream(projector, in: key, run: " r ")
        projector.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "\tr\n"))
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["reply-r"])
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: reply("done")))
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["done"])
    }

    @Test func legacyTerminalClearsUntaggedStream() throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        projector.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: nil))
        projector.applyCommittedSocketEvent(.streamEvent(
            chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "draft")
        ))
        #expect(store.activeRunIdBySessionKey[key] == nil)
        #expect(store.reducerBySessionKey[key]?.partialText == "draft")
        let terminal = reply("legacy").with { $0.deliveryRunId = nil }
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: terminal))
        #expect(store.runnerStates[key] == "idle")
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)
        #expect(store.reducerBySessionKey[key]?.partialText == "")
    }

    @Test func sparseTerminalInheritsExactPersistedRunOwnership() throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        stream(projector, in: key)
        let persisted = reply("rest")
        projector.reconcileLatestMessagesPage(fresh: [persisted], hasMore: false, for: key)
        let sparse = persisted.with { $0.deliveryRunId = nil }
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: sparse))
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["rest"])
        #expect(store.messagesBySessionKey[key]?.first?.deliveryRunId == "r")
        #expect(store.activeRunIdBySessionKey[key] == nil)
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)
    }

    @Test func latestPageCommitOmitsTombstones() async throws {
        let store = try makeStore()
        let local = try LocalStore.openInMemory(account: AccountIdentityKey(serverURL: "https://claw.example", userId: "u1"))
        defer { try? local.close() }
        let router = store.activeEventRouter
        router.bind(localStore: local)
        let ticket = store.sharedData.threadLedger.beginFetch(for: key)
        let projector = SocketEventProjector(store: store)
        projector.applyCommittedSocketEvent(.messageDeleted(chatJid: key, messageId: "gone"))
        projector.reconcileLatestMessagesPage(
            fresh: [reply("gone", run: "old"), reply("kept")], hasMore: true, for: key, ticket: ticket
        )
        await router.drainPendingWrites()
        let warm = try await local.reader.fetchMessages(sessionKey: key)
        #expect(warm.map(\.id) == ["kept"])
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["kept"])
    }

    @Test func olderPageCommitOmitsTombstones() async throws {
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in
            (200, """
            {"messages":[
              {"id":"gone","chat_jid":"web:main#agent:visible","sender":"u","sender_name":"U","content":"deleted","timestamp":"2026-11-01T00:00:00Z","is_from_me":false,"ingest_sequence":1},
              {"id":"kept","chat_jid":"web:main#agent:visible","sender":"u","sender_name":"U","content":"older","timestamp":"2026-11-02T00:00:00Z","is_from_me":false,"ingest_sequence":2}
            ],"hasMore":false}
            """)
        }
        let store = try makeStore(transport: transport)
        let local = try LocalStore.openInMemory(account: AccountIdentityKey(serverURL: "https://claw.example", userId: "u1"))
        defer { try? local.close() }
        let router = store.activeEventRouter
        router.bind(localStore: local)
        store.messagesBySessionKey[key] = [reply("tail").with { $0.ingestSequence = 3 }]
        store.hasMoreMessagesBySessionKey[key] = true
        store.applyCommittedSocketEvent(.messageDeleted(chatJid: key, messageId: "gone"))
        await store.loadOlderMessages()
        await router.drainPendingWrites()
        let warm = try await local.reader.fetchMessages(sessionKey: key)
        #expect(warm.map(\.id) == ["kept"])
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["kept", "tail"])
    }

    @Test func onlyAcceptedLatestPageAdvancesFullPageClock() throws {
        let store = try makeStore()
        let empty = store.sharedData.threadLedger.beginFetch(for: key)
        AppStoreSyncExecutor.applyResyncPage(
            MessagePageRefresh.Result(messages: [], hasMore: false, delta: nil),
            for: key, store: store, liveGen: 0, ticket: empty
        )
        #expect(store.sharedData.threadLedger.lastFullPageAtBySessionKey[key] == nil)
        let stale = store.sharedData.threadLedger.beginFetch(for: key)
        let delta = store.sharedData.threadLedger.beginFetch(for: key)
        let deltaRow = reply("delta")
        AppStoreSyncExecutor.applyResyncPage(
            MessagePageRefresh.Result(messages: [deltaRow], hasMore: false, delta: MessageDeltaPage(messages: [deltaRow], honored: true)),
            for: key, store: store, liveGen: 0, ticket: delta
        )
        #expect(store.sharedData.threadLedger.lastFullPageAtBySessionKey[key] == nil)
        AppStoreSyncExecutor.applyResyncPage(
            MessagePageRefresh.Result(messages: [reply("stale")], hasMore: false, delta: nil),
            for: key, store: store, liveGen: 0, ticket: stale
        )
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["delta"])
        #expect(store.sharedData.threadLedger.lastFullPageAtBySessionKey[key] == nil)
        let latest = store.sharedData.threadLedger.beginFetch(for: key)
        AppStoreSyncExecutor.applyResyncPage(
            MessagePageRefresh.Result(messages: [reply("latest")], hasMore: false, delta: nil),
            for: key, store: store, liveGen: 0, ticket: latest
        )
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["latest"])
        #expect(store.sharedData.threadLedger.lastFullPageAtBySessionKey[key] != nil)
    }

    @Test func gapBackfillReplayWithPartialStreamSettlesReducerWithoutOrphanSynthetic() throws {
        let baseNow = Date(timeIntervalSince1970: 1_767_143_940) // 2026-12-31T01:19:00Z
        let store = try makeStore(now: { baseNow })
        let fullText = "已把剩余无人跟进的 3 个高价值独立工单全部分派，各路回流后统一做模拟器截图验收及 `codex_review`。"
        let tailDelta = "模拟器截图验收及 `codex_review`。"
        let persisted = ChatMessage(
            id: "msg-persisted-1",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: fullText,
            timestamp: HCISO8601.fractional.string(from: baseNow.addingTimeInterval(15)),
            isFromMe: true,
            turnId: "turn-durable-1",
            sourceKind: "sdk_final"
        )

        // 1. Live turn receives only a tail delta after a reconnect/gap.
        store.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-ws-1"))
        store.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: tailDelta, runId: "run-ws-1")
        ))
        // 2. REST backfill lands the full persisted message (with deliveryRunId == nil) before replay.
        let ticket = store.sharedData.threadLedger.beginFetch(for: key, at: baseNow.addingTimeInterval(16))
        _ = SocketEventProjector(store: store).reconcileLatestMessagesPage(
            fresh: [persisted], hasMore: false, for: key, ticket: ticket
        )
        // 3. Even when deduplicated new_message is suppressed by backfill, buffered agent_reply /
        //    run_finished settles reducer cleanly against live memory without minting reply-*.
        store.applyCommittedSocketEvent(.agentReply(chatJid: key, text: tailDelta, runId: "run-ws-1"))
        store.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-ws-1"))

        #expect(store.reducerBySessionKey[key]?.isStreaming == false)
        #expect(store.reducerBySessionKey[key]?.partialText == "")
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["msg-persisted-1"])
    }

    @Test func streamBatchWithSameRunIdPreservesAllCoalescedDeltasAndHandlesMidBatchRunTransition() throws {
        let store = try makeStore()
        store.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        let sameRunBatch = LiveTurnStreamBatch(
            sessionKey: key,
            events: [
                StreamEventPayload(eventType: "text_delta", text: "Hello ", runId: "run-1"),
                StreamEventPayload(eventType: "text_delta", text: "world", runId: "run-1"),
                StreamEventPayload(eventType: "text_delta", text: "!", runId: "run-1"),
            ],
            flushedBeforeTerminal: false
        )
        store.eventRouterDidEmitStreamBatch(sameRunBatch)
        #expect(store.reducerBySessionKey[key]?.partialText == "Hello world!")

        // Mid-batch transition flushes run-1's trailing delta before settling into synthetic reply-run-1,
        // and starts run-2 cleanly without leaking any run-1 text into run-2's live partialText.
        let crossRunBatch = LiveTurnStreamBatch(
            sessionKey: key,
            events: [
                StreamEventPayload(eventType: "text_delta", text: " tail", runId: "run-1"),
                StreamEventPayload(eventType: "text_delta", text: "New ", runId: "run-2"),
                StreamEventPayload(eventType: "text_delta", text: "turn", runId: "run-2"),
            ],
            flushedBeforeTerminal: false
        )
        store.eventRouterDidEmitStreamBatch(crossRunBatch)
        #expect(store.messagesBySessionKey[key]?.first(where: { $0.id == "reply-run-1" })?.content == "Hello world! tail")
        #expect(store.activeRunIdBySessionKey[key] == "run-2")
        #expect(store.reducerBySessionKey[key]?.partialText == "New turn")
    }

    @Test func explicitRunStartedClearsStaleUntaggedTailFragmentWithoutCrossTurnConcatenation() throws {
        let baseNow = Date(timeIntervalSince1970: 1_767_144_000)
        let store = try makeStore(now: { baseNow })
        let fullText = "已把剩余无人跟进的 3 个高价值独立工单全部分派，各路回流后统一做模拟器截图验收及 `codex_review`。"
        let tailDelta = "模拟器截图验收及 `codex_review`。"
        let persisted = ChatMessage(
            id: "msg-turn-1",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: fullText,
            timestamp: HCISO8601.fractional.string(from: baseNow),
            isFromMe: true,
            sourceKind: "sdk_final"
        )
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [persisted], hasMore: false, for: key)

        // 1. Late untagged tail delta reopens reducer with previous==nil, then explicit WS run_started(run-2) arrives.
        store.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: tailDelta, runId: nil)
        ))
        #expect(store.reducerBySessionKey[key]?.partialText == tailDelta)
        store.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-2"))
        store.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: "好的，开始处理", runId: "run-2")
        ))
        #expect(store.reducerBySessionKey[key]?.partialText == "好的，开始处理")
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["msg-turn-1"])

        // 2. Untagged WS run_started(nil) while a prior untagged stream has leftover tail resets reducer cleanly.
        let store2 = try makeStore(now: { baseNow })
        SocketEventProjector(store: store2).reconcileLatestMessagesPage(fresh: [persisted], hasMore: false, for: key)
        store2.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: tailDelta, runId: nil)
        ))
        store2.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: nil))
        store2.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: "纯新轮回复", runId: nil)
        ))
        #expect(store2.reducerBySessionKey[key]?.partialText == "纯新轮回复")
        #expect(store2.messagesBySessionKey[key]?.map(\.id) == ["msg-turn-1"])

        // 3. Even if run_started(run-3) is lost in a gap, adopting run-3 onto a persisted tail fragment resets cleanly.
        let store3 = try makeStore(now: { baseNow })
        SocketEventProjector(store: store3).reconcileLatestMessagesPage(fresh: [persisted], hasMore: false, for: key)
        store3.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: tailDelta, runId: nil)
        ))
        store3.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: "第三轮新内容", runId: "run-3")
        ))
        #expect(store3.reducerBySessionKey[key]?.partialText == "第三轮新内容")
        #expect(store3.messagesBySessionKey[key]?.map(\.id) == ["msg-turn-1"])
    }

    @Test(arguments: ["runFinished", "idleSnapshot"])
    func terminalFinishSkipsOrphanSyntheticWhenPartialAlreadyPersistedAndResetsWhitespace(mode: String) throws {
        let baseNow = Date(timeIntervalSince1970: 1_767_144_100)
        let store = try makeStore(now: { baseNow })
        let fullText = "已把剩余无人跟进的 3 个高价值独立工单全部分派，各路回流后统一做模拟器截图验收及 `codex_review`。"
        let tailDelta = "模拟器截图验收及 `codex_review`。"
        let persisted = ChatMessage(
            id: "msg-rest-1",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: fullText,
            timestamp: HCISO8601.fractional.string(from: baseNow.addingTimeInterval(5)),
            isFromMe: true,
            sourceKind: "sdk_final"
        )
        store.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-gap-1"))
        store.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: tailDelta, runId: "run-gap-1")
        ))
        // REST backfill lands full reply while WS new_message was lost in the gap.
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [persisted], hasMore: false, for: key)

        if mode == "runFinished" {
            store.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-gap-1"))
        } else {
            store.applyCommittedSocketEvent(.activeRunSnapshot(runs: [], queuedChatJids: []))
        }
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["msg-rest-1"])
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)
        #expect(store.reducerBySessionKey[key]?.partialText == "")
        #expect(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == nil)

        // Whitespace-only delta + steps are also wiped completely on finish/idle transition.
        store.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-ws-empty"))
        store.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: "\n  ", runId: "run-ws-empty")
        ))
        if mode == "runFinished" {
            store.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-ws-empty"))
        } else {
            store.applyCommittedSocketEvent(.activeRunSnapshot(runs: [], queuedChatJids: []))
        }
        #expect(store.reducerBySessionKey[key]?.partialText == "")
        #expect(store.sharedData.reducerOwnerRunIdBySessionKey[key] == nil)
    }

    @Test func untaggedRunStartedKeepsRestConfirmedRunOwnerAndNestedSubagentRunIdNeverHijacksMainRun() throws {
        let store = try makeStore()
        // 1. REST POST /messages confirms run-rest-1 on an empty reducer, then WS run_started omits runId
        //    (both before AND after the first delta of run-rest-1) without dropping run-rest-1's ownership.
        store.startRun(chatJid: key, runId: "run-rest-1")
        store.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: nil))
        #expect(store.activeRunIdBySessionKey[key] == "run-rest-1")
        store.eventRouterDidEmitStreamBatch(LiveTurnStreamBatch(
            sessionKey: key,
            events: [StreamEventPayload(eventType: "text_delta", text: "Hello ", runId: "run-rest-1")],
            flushedBeforeTerminal: false
        ))
        // Late untagged WS run_started(nil) arriving AFTER first delta must NOT clear run-rest-1.
        store.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: nil))
        #expect(store.activeRunIdBySessionKey[key] == "run-rest-1")
        store.eventRouterDidEmitStreamBatch(LiveTurnStreamBatch(
            sessionKey: key,
            events: [StreamEventPayload(eventType: "text_delta", text: "world", runId: "run-rest-1")],
            flushedBeforeTerminal: false
        ))
        #expect(store.reducerBySessionKey[key]?.partialText == "Hello world")

        // 2. Nested subagent stream event (including status:interrupted or inner runId) must NOT
        //    freeze, idle, supersede, or reset the main session turn.
        store.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "status",
                statusText: "interrupted",
                parentToolUseId: "tu-sub",
                isNested: true,
                runId: "run-rest-1"
            )
        ))
        #expect(store.reducerBySessionKey[key]?.isInterrupted == false)
        #expect(store.reducerBySessionKey[key]?.isStreaming == true)
        #expect(store.runnerStates[key] == "running")
        store.eventRouterDidEmitStreamBatch(LiveTurnStreamBatch(
            sessionKey: key,
            events: [
                StreamEventPayload(eventType: "text_delta", text: "subagent noise", parentToolUseId: "tu-sub", isNested: true, runId: "sub-run-99"),
                StreamEventPayload(eventType: "text_delta", text: "!", runId: "run-rest-1"),
            ],
            flushedBeforeTerminal: false
        ))
        #expect(store.activeRunIdBySessionKey[key] == "run-rest-1")
        #expect(store.reducerBySessionKey[key]?.partialText == "Hello world!")
        #expect(store.messagesBySessionKey[key]?.isEmpty ?? true)
    }

    @Test func shortPriorPersistedReplyNeverSwallowsLongerNewTurnAndPersistedCoverMergesLocalSteps() throws {
        let baseNow = Date(timeIntervalSince1970: 1_767_144_200)
        let store = try makeStore(now: { baseNow })
        let shortOld = ChatMessage(
            id: "msg-ok",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "OK",
            timestamp: HCISO8601.fractional.string(from: baseNow),
            isFromMe: true,
            sourceKind: "sdk_final"
        )
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [shortOld], hasMore: false, for: key)

        // 1. New turn starting with "OK, ..." must NOT be swallowed by shorter persisted "OK".
        store.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-longer"))
        store.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: "OK, here is the complete implementation plan.", runId: "run-longer")
        ))
        store.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-longer"))
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["msg-ok", "reply-run-longer"])

        // 2. When REST already landed the full reply without steps, finishing with a tail fragment merges local steps.
        let store2 = try makeStore(now: { baseNow })
        let fullText = "已把剩余无人跟进的 3 个高价值独立工单全部分派，各路回流后统一做模拟器截图验收及 `codex_review`。"
        let tailDelta = "模拟器截图验收及 `codex_review`。"
        let persistedNoSteps = ChatMessage(
            id: "msg-no-steps",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: fullText,
            timestamp: HCISO8601.fractional.string(from: baseNow.addingTimeInterval(5)),
            isFromMe: true,
            sourceKind: "sdk_final"
        )
        store2.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-steps"))
        store2.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "tool_use_start", toolUseId: "tu-1", toolName: "Read", runId: "run-steps")
        ))
        store2.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: tailDelta, runId: "run-steps")
        ))
        SocketEventProjector(store: store2).reconcileLatestMessagesPage(fresh: [persistedNoSteps], hasMore: false, for: key)
        store2.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-steps"))
        #expect(store2.messagesBySessionKey[key]?.map(\.id) == ["msg-no-steps"])
        #expect(store2.messagesBySessionKey[key]?.first?.steps?.first?.toolUseId == "tu-1")
    }

    @Test func historicalUntaggedReplyNeverSwallowsNewTurnAndDeterministicRunIdTakesPrecedence() throws {
        let baseNow = Date(timeIntervalSince1970: 1_767_144_500)
        let repeatedText = "这是一段超过十六个字符的历史回复正文，用于验证重试和排队执行时不会被吞掉。"
        let prefixText = "这是一段超过十六个字符的历史回复正文"

        // 1. Existing untagged reply at tail + retry/queued run without new user message producing
        //    identical text or >=16-char prefix must NOT swallow the new reply or attach steps to old row.
        let store = try makeStore(now: { baseNow })
        let historical = ChatMessage(
            id: "msg-historical", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: repeatedText, timestamp: HCISO8601.fractional.string(from: baseNow),
            isFromMe: true, sourceKind: "sdk_final"
        )
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [historical], hasMore: false, for: key)

        store.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-retry-1"))
        store.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "tool_use_start", toolUseId: "tu-retry", toolName: "Read", runId: "run-retry-1")
        ))
        store.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: repeatedText, runId: "run-retry-1")
        ))
        store.applyCommittedSocketEvent(.agentReply(chatJid: key, text: repeatedText, runId: "run-retry-1"))
        store.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-retry-1"))
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["msg-historical", "reply-run-retry-1"])
        #expect(store.messagesBySessionKey[key]?.first(where: { $0.id == "msg-historical" })?.steps == nil)
        #expect(store.messagesBySessionKey[key]?.first(where: { $0.id == "reply-run-retry-1" })?.steps?.first?.toolUseId == "tu-retry")

        // Same check for runFinished-only with >=16-char prefix.
        let storePrefix = try makeStore(now: { baseNow })
        SocketEventProjector(store: storePrefix).reconcileLatestMessagesPage(fresh: [historical], hasMore: false, for: key)
        storePrefix.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-retry-prefix"))
        storePrefix.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "tool_use_start", toolUseId: "tu-prefix", toolName: "Read", runId: "run-retry-prefix")
        ))
        storePrefix.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: prefixText, runId: "run-retry-prefix")
        ))
        storePrefix.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-retry-prefix"))
        #expect(storePrefix.messagesBySessionKey[key]?.map(\.id) == ["msg-historical", "reply-run-retry-prefix"])
        #expect(storePrefix.messagesBySessionKey[key]?.first(where: { $0.id == "msg-historical" })?.steps == nil)

        // Follow-up REST refresh requested AFTER reply-run-retry-prefix was written (not in-flight)
        // containing only `historical` must still preserve reply-run-retry-prefix and its steps.
        let laterTicket = storePrefix.sharedData.threadLedger.beginFetch(for: key, at: baseNow.addingTimeInterval(10))
        _ = SocketEventProjector(store: storePrefix).reconcileLatestMessagesPage(
            fresh: [historical], hasMore: false, for: key, ticket: laterTicket
        )
        #expect(storePrefix.messagesBySessionKey[key]?.map(\.id) == ["msg-historical", "reply-run-retry-prefix"])
        #expect(storePrefix.messagesBySessionKey[key]?.first(where: { $0.id == "msg-historical" })?.steps == nil)
        #expect(storePrefix.messagesBySessionKey[key]?.first(where: { $0.id == "msg-historical" })?.deliveryRunId == nil)
        #expect(storePrefix.messagesBySessionKey[key]?.first(where: { $0.id == "reply-run-retry-prefix" })?.steps?.first?.toolUseId == "tu-prefix")

        // 2. Cold-start hydrate landing an old reply predating runStartedAt must NOT swallow the new turn.
        let storeCold = try makeStore(now: { baseNow })
        let ancient = ChatMessage(
            id: "msg-ancient", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: repeatedText, timestamp: HCISO8601.fractional.string(from: baseNow.addingTimeInterval(-600)),
            isFromMe: true, sourceKind: "sdk_final"
        )
        storeCold.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-cold"))
        storeCold.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: prefixText, runId: "run-cold")
        ))
        SocketEventProjector(store: storeCold).reconcileLatestMessagesPage(fresh: [ancient], hasMore: false, for: key)
        storeCold.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-cold"))
        #expect(storeCold.messagesBySessionKey[key]?.map(\.id) == ["msg-ancient", "reply-run-cold"])
        let coldLaterTicket = storeCold.sharedData.threadLedger.beginFetch(for: key, at: baseNow.addingTimeInterval(10))
        _ = SocketEventProjector(store: storeCold).reconcileLatestMessagesPage(
            fresh: [ancient], hasMore: false, for: key, ticket: coldLaterTicket
        )
        #expect(storeCold.messagesBySessionKey[key]?.map(\.id) == ["msg-ancient", "reply-run-cold"])

        // 3. Deterministic deliveryRunId match takes precedence over a later untagged row with matching tail.
        let storeRunPref = try makeStore(now: { baseNow })
        let sharedTail = "统一的末尾验证总结文本超过十六个字。"
        let msgRunA = ChatMessage(
            id: "msg-run-a", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "第一条回复：" + sharedTail, timestamp: HCISO8601.fractional.string(from: baseNow.addingTimeInterval(2)),
            isFromMe: true, deliveryRunId: "run-A", sourceKind: "sdk_final"
        )
        let msgUntaggedLater = ChatMessage(
            id: "msg-untagged-later", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "第二条无标识回复：" + sharedTail, timestamp: HCISO8601.fractional.string(from: baseNow.addingTimeInterval(4)),
            isFromMe: true, sourceKind: "sdk_final"
        )
        storeRunPref.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-A"))
        storeRunPref.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "tool_use_start", toolUseId: "tu-run-a", toolName: "Read", runId: "run-A")
        ))
        storeRunPref.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: sharedTail, runId: "run-A")
        ))
        SocketEventProjector(store: storeRunPref).reconcileLatestMessagesPage(
            fresh: [msgRunA, msgUntaggedLater], hasMore: false, for: key
        )
        storeRunPref.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-A"))
        #expect(storeRunPref.messagesBySessionKey[key]?.map(\.id) == ["msg-run-a", "msg-untagged-later"])
        #expect(storeRunPref.messagesBySessionKey[key]?.first(where: { $0.id == "msg-run-a" })?.steps?.first?.toolUseId == "tu-run-a")
        #expect(storeRunPref.messagesBySessionKey[key]?.first(where: { $0.id == "msg-untagged-later" })?.steps == nil)

        // 4. Orphan partial cleanup via REST snapshot preserves steps and clears unsettledPriorRunIds.
        let storeOrphan = try makeStore(now: { baseNow.addingTimeInterval(10) })
        let u1 = ChatMessage(
            id: "u1", chatJid: key, sender: "user", senderName: "User",
            content: "继续", timestamp: HCISO8601.fractional.string(from: baseNow), isFromMe: false
        )
        let persistedFull = ChatMessage(
            id: "msg-persisted-orphan", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "完整的服务端回复内容，结尾包含" + sharedTail,
            timestamp: HCISO8601.fractional.string(from: baseNow.addingTimeInterval(2)),
            isFromMe: true, sourceKind: "sdk_final"
        )
        let orphanStep = StreamingStep(id: "st-o", kind: .tool, status: .done, toolUseId: "tu-orphan", toolName: "Bash")
        let orphanSynthetic = ChatMessage(
            id: "reply-run-orphan", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: sharedTail, timestamp: HCISO8601.fractional.string(from: baseNow.addingTimeInterval(3)),
            isFromMe: true, deliveryRunId: "run-orphan", steps: [orphanStep]
        )
        storeOrphan.messagesBySessionKey[key] = [u1, persistedFull, orphanSynthetic]
        storeOrphan.sharedData.threadLedger.markLiveWrite(orphanSynthetic, for: key, at: baseNow.addingTimeInterval(3))
        storeOrphan.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] = ["run-orphan"]
        let ticket = storeOrphan.sharedData.threadLedger.beginFetch(for: key, at: baseNow.addingTimeInterval(8))
        _ = SocketEventProjector(store: storeOrphan).reconcileLatestMessagesPage(
            fresh: [u1, persistedFull], hasMore: false, for: key, ticket: ticket
        )
        #expect(storeOrphan.messagesBySessionKey[key]?.map(\.id) == ["u1", "msg-persisted-orphan"])
        #expect(storeOrphan.messagesBySessionKey[key]?.first(where: { $0.id == "msg-persisted-orphan" })?.steps?.first?.toolUseId == "tu-orphan")
        #expect(storeOrphan.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == nil)
    }

    @Test func earlyUntaggedRetryPrefixAndStepsBeforeRunStartedArePreservedNotAttachedToHistorical() throws {
        let baseNow = Date(timeIntervalSince1970: 1_767_145_000)
        let historicalText = "这是一段超过十六个字符的历史回复正文，用于验证重试和排队执行时不会被吞掉。"
        let prefixText = "这是一段超过十六个字符的历史回复正文"
        let suffixContinuation = "，这是新重试轮次的补充后半段。"
        let historical = ChatMessage(
            id: "msg-historical-early", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: historicalText, timestamp: HCISO8601.fractional.string(from: baseNow),
            isFromMe: true, sourceKind: "sdk_final"
        )

        // 1. Retry emits untagged tool step + >=16-char prefix BEFORE run_started(B):
        //    startRun must adopt run B without resetting partialText or writing steps into historical.
        let storeWithSteps = try makeStore(now: { baseNow })
        SocketEventProjector(store: storeWithSteps).reconcileLatestMessagesPage(fresh: [historical], hasMore: false, for: key)
        storeWithSteps.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "tool_use_start", toolUseId: "tu-early-retry", toolName: "Read", runId: nil)
        ))
        storeWithSteps.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: prefixText, runId: nil)
        ))
        storeWithSteps.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-B"))
        #expect(storeWithSteps.reducerBySessionKey[key]?.partialText == prefixText)
        #expect(storeWithSteps.reducerBySessionKey[key]?.steps.first?.toolUseId == "tu-early-retry")
        #expect(storeWithSteps.messagesBySessionKey[key]?.first(where: { $0.id == "msg-historical-early" })?.steps == nil)

        storeWithSteps.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: suffixContinuation, runId: "run-B")
        ))
        storeWithSteps.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-B"))
        #expect(storeWithSteps.messagesBySessionKey[key]?.map(\.id) == ["msg-historical-early", "reply-run-B"])
        #expect(storeWithSteps.messagesBySessionKey[key]?.first(where: { $0.id == "msg-historical-early" })?.steps == nil)
        #expect(storeWithSteps.messagesBySessionKey[key]?.first(where: { $0.id == "reply-run-B" })?.content == prefixText + suffixContinuation)
        #expect(storeWithSteps.messagesBySessionKey[key]?.first(where: { $0.id == "reply-run-B" })?.steps?.first?.toolUseId == "tu-early-retry")

        // 2. Retry emits untagged >=16-char prefix (no tool steps) BEFORE run_started(B):
        //    startRun must still preserve the early prefix instead of mistaking it for tail residue.
        let storeTextOnly = try makeStore(now: { baseNow })
        SocketEventProjector(store: storeTextOnly).reconcileLatestMessagesPage(fresh: [historical], hasMore: false, for: key)
        storeTextOnly.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: prefixText, runId: nil)
        ))
        storeTextOnly.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-B-text"))
        #expect(storeTextOnly.reducerBySessionKey[key]?.partialText == prefixText)
        storeTextOnly.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: suffixContinuation, runId: "run-B-text")
        ))
        #expect(storeTextOnly.reducerBySessionKey[key]?.partialText == prefixText + suffixContinuation)
        storeTextOnly.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-B-text"))
        #expect(storeTextOnly.messagesBySessionKey[key]?.map(\.id) == ["msg-historical-early", "reply-run-B-text"])
        #expect(storeTextOnly.messagesBySessionKey[key]?.first(where: { $0.id == "reply-run-B-text" })?.content == prefixText + suffixContinuation)

        // 3. Replaying a pre-existing historical message whose content ends with the new run's
        //    active >=16-char text (even within 1s of runStart) must NOT terminate the new run.
        let longTail = "模拟器截图验收及 `codex_review` 补充确认。"
        let storeReplayGuard = try makeStore(now: { baseNow })
        let histWithSuffix = ChatMessage(
            id: "msg-hist-suffix", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "历史前言：" + longTail,
            timestamp: HCISO8601.fractional.string(from: baseNow),
            isFromMe: true, sourceKind: "sdk_final"
        )
        SocketEventProjector(store: storeReplayGuard).reconcileLatestMessagesPage(fresh: [histWithSuffix], hasMore: false, for: key)
        storeReplayGuard.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-new-suffix"))
        storeReplayGuard.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: longTail, runId: "run-new-suffix")
        ))
        storeReplayGuard.applyCommittedSocketEvent(.newMessage(chatJid: key, message: histWithSuffix))
        #expect(storeReplayGuard.reducerBySessionKey[key]?.isStreaming == true)
        #expect(storeReplayGuard.activeRunIdBySessionKey[key] == "run-new-suffix")
        #expect(storeReplayGuard.reducerBySessionKey[key]?.partialText == longTail)

        // 4. Merging into an already-persisted untagged reply preserves `deliveryRunId`, and a
        //    deterministic `deliveryRunId` match wins even when server finalization altered text.
        let storeRunIdPreserve = try makeStore(now: { baseNow })
        storeRunIdPreserve.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-preserve-id"))
        storeRunIdPreserve.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: longTail, runId: "run-preserve-id")
        ))
        let persistedUntagged = ChatMessage(
            id: "msg-untagged-new", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "完整回复：" + longTail,
            timestamp: HCISO8601.fractional.string(from: baseNow.addingTimeInterval(2)),
            isFromMe: true, sourceKind: "sdk_final"
        )
        SocketEventProjector(store: storeRunIdPreserve).reconcileLatestMessagesPage(fresh: [persistedUntagged], hasMore: false, for: key)
        storeRunIdPreserve.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-preserve-id"))
        #expect(storeRunIdPreserve.messagesBySessionKey[key]?.map(\.id) == ["msg-untagged-new"])
        #expect(storeRunIdPreserve.messagesBySessionKey[key]?.first?.deliveryRunId == "run-preserve-id")

        let storeRevisedRun = try makeStore(now: { baseNow })
        storeRevisedRun.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-revised"))
        storeRevisedRun.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "tool_use_start", toolUseId: "tu-rev", toolName: "Read", runId: "run-revised")
        ))
        storeRevisedRun.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: "草稿正文被服务端最终修订为更短文本", runId: "run-revised")
        ))
        let revisedPersisted = ChatMessage(
            id: "msg-revised", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "精简终稿",
            timestamp: HCISO8601.fractional.string(from: baseNow.addingTimeInterval(2)),
            isFromMe: true, deliveryRunId: "run-revised", sourceKind: "sdk_final"
        )
        SocketEventProjector(store: storeRevisedRun).reconcileLatestMessagesPage(fresh: [revisedPersisted], hasMore: false, for: key)
        storeRevisedRun.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-revised"))
        #expect(storeRevisedRun.messagesBySessionKey[key]?.map(\.id) == ["msg-revised"])
        #expect(storeRevisedRun.messagesBySessionKey[key]?.first?.steps?.first?.toolUseId == "tu-rev")
    }
}
