import Foundation
import Testing
@testable import HappyClawKit

@Suite("ChatMessage SendKey, ChatRowKeys & StreamTurnReducer Snapshot Fence")
struct ChatMessageSendKeyTests {
    private func makeUserMessage(
        id: String,
        content: String = "hello",
        clientMessageId: String? = nil,
        deliveryStatus: String? = nil
    ) -> ChatMessage {
        ChatMessage(
            id: id,
            chatJid: "ws#agent:s1",
            sender: "u1",
            senderName: "Me",
            content: content,
            timestamp: "2026-12-26T00:00:00Z",
            isFromMe: false,
            deliveryStatus: deliveryStatus,
            clientMessageId: clientMessageId
        )
    }

    private func makeAssistantMessage(
        id: String,
        content: String = "answer",
        deliveryRunId: String? = nil,
        sourceKind: String? = nil
    ) -> ChatMessage {
        ChatMessage(
            id: id,
            chatJid: "ws#agent:s1",
            sender: "assistant",
            senderName: "HappyClaw",
            content: content,
            timestamp: "2026-12-26T00:00:01Z",
            isFromMe: true,
            deliveryRunId: deliveryRunId,
            sourceKind: sourceKind
        )
    }

    @Test("Optimistic user bubble, local echo, WS echo, and REST row share the exact same sendKey")
    func userMessageSendKeySurvivesOptimisticToServerSwap() {
        let clientId = "client-uuid-123"
        let pending = makeUserMessage(id: clientId, clientMessageId: clientId, deliveryStatus: "sending")
        let localEcho = makeUserMessage(id: "local-temp-1", clientMessageId: clientId)
        let serverRow = makeUserMessage(id: "srv-msg-999", clientMessageId: clientId)

        #expect(pending.isOptimistic)
        #expect(localEcho.isOptimistic)
        #expect(!serverRow.isOptimistic)
        #expect(pending.sendKey == "client:\(clientId)")
        #expect(localEcho.sendKey == pending.sendKey)
        #expect(serverRow.sendKey == pending.sendKey)

        let beforeRows = ChatRowKeys.keyed([pending])
        let afterRows = ChatRowKeys.keyed([serverRow])
        #expect(beforeRows.map(\.id) == afterRows.map(\.id))
        #expect(ChatRowKeys.key(of: serverRow.id, in: [serverRow]) == pending.sendKey)
    }

    @Test("Synthetic streaming reply and persisted terminal reply share sendKey via deliveryRunId")
    func assistantSyntheticAndPersistedReplyShareSendKey() {
        let synthetic = makeAssistantMessage(id: "reply-run-42", deliveryRunId: "run-42")
        let persisted = makeAssistantMessage(id: "srv-assistant-7", deliveryRunId: "run-42")
        let scheduled = makeAssistantMessage(id: "sched-1", deliveryRunId: "run-42", sourceKind: "scheduled_task_result")

        #expect(synthetic.isOptimistic)
        #expect(!persisted.isOptimistic)
        #expect(synthetic.sendKey == "run:run-42")
        #expect(persisted.sendKey == synthetic.sendKey)
        // Scheduled task results never collide with a live turn's sendKey.
        #expect(scheduled.sendKey == "sched-1")
    }

    @Test("ChatRowKeys.keyed guarantees unique keys even on sendKey or id collisions")
    func rowKeysGuaranteesUniqueness() {
        let first = makeAssistantMessage(id: "m1", deliveryRunId: "run-1")
        let secondSameRun = makeAssistantMessage(id: "m2", deliveryRunId: "run-1")
        let duplicateId = makeAssistantMessage(id: "m2", deliveryRunId: "run-1")

        let keyed = ChatRowKeys.keyed([first, secondSameRun, duplicateId])
        #expect(keyed.map(\.id) == ["run:run-1", "m2", "m2#2"])
        #expect(Set(keyed.map(\.id)).count == 3)
        #expect(ChatRowKeys.key(of: "m1", in: [first, secondSameRun]) == "run:run-1")
        #expect(ChatRowKeys.key(of: "run:run-1", in: [first, secondSameRun]) == "run:run-1")
        #expect(ChatRowKeys.key(of: "missing", in: [first]) == "missing")

        // Windowed slice straddling two rows of the same `deliveryRunId` keeps exact full-timeline keys.
        let slice = ChatRowKeys.keyedSlice(of: [first, secondSameRun, duplicateId], startIndex: 1)
        #expect(slice.map(\.id) == ["m2", "m2#2"])
    }

    @Test("StreamTurnReducer.applySnapshot respects requestedAt recency fence over newer live writes")
    func reducerSnapshotRecencyFenceProtectsLiveWrites() {
        var reducer = StreamTurnReducer()
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let t1 = t0.addingTimeInterval(2)

        // Live writes happen at T1 (after a stale snapshot was requested at T0).
        reducer.apply(StreamEventPayload(
            eventType: "tool_use_start",
            toolUseId: "tool-live",
            toolName: "Read"
        ), nowMs: t1.timeIntervalSince1970 * 1000)
        reducer.apply(StreamEventPayload(
            eventType: "text_delta",
            text: "newer live output"
        ), nowMs: t1.timeIntervalSince1970 * 1000)
        reducer.apply(StreamEventPayload(
            eventType: "todo_update",
            todos: [TodoItem(id: "1", content: "Live task", status: "in_progress")]
        ), nowMs: t1.timeIntervalSince1970 * 1000)

        #expect(reducer.lastLiveWriteAt == t1)

        // Stale snapshot requested at T0 arrives late with empty tools, empty todos, older text.
        let staleSnapshot = StreamSnapshotPayload(
            partialText: "older",
            thinkingText: "",
            isThinking: false,
            awaitingModel: true,
            activeTools: [],
            systemStatus: "idle",
            todos: []
        )
        reducer.applySnapshot(staleSnapshot, requestedAt: t0, nowMs: t1.addingTimeInterval(1).timeIntervalSince1970 * 1000)

        #expect(reducer.partialText == "newer live output")
        #expect(reducer.todos.map(\.content) == ["Live task"])
        #expect(reducer.awaitingModel == false)
        #expect(reducer.activeToolSteps.map(\.toolUseId) == ["tool-live"])

        // A newer snapshot requested at T2 > T1 authoritatively updates todos and closes finished tools.
        let t2 = t1.addingTimeInterval(3)
        let freshSnapshot = StreamSnapshotPayload(
            partialText: "newer live output — completed",
            thinkingText: "",
            isThinking: false,
            awaitingModel: false,
            activeTools: [],
            systemStatus: nil,
            todos: [TodoItem(id: "1", content: "Done task", status: "completed")]
        )
        reducer.applySnapshot(freshSnapshot, requestedAt: t2, nowMs: t2.timeIntervalSince1970 * 1000)

        #expect(reducer.partialText == "newer live output — completed")
        #expect(reducer.todos.map(\.content) == ["Done task"])
        #expect(reducer.activeToolSteps.isEmpty)
    }

    @Test("StreamTurnReducer.applySnapshot ignores stale interrupted status and never reopens settled thinking or tool steps")
    func reducerStaleSnapshotCannotInterruptOrReopenSettledSteps() {
        var reducer = StreamTurnReducer()
        let t0 = Date(timeIntervalSince1970: 1_700_000_500)
        let t1 = t0.addingTimeInterval(2)
        let t1Ms = t1.timeIntervalSince1970 * 1000

        reducer.apply(StreamEventPayload(eventType: "thinking_start"), nowMs: t1Ms)
        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "done thinking"), nowMs: t1Ms)
        reducer.apply(StreamEventPayload(eventType: "thinking_end", thinkingDurationMs: 500), nowMs: t1Ms)
        reducer.apply(StreamEventPayload(eventType: "tool_use_start", toolUseId: "t-done", toolName: "Read"), nowMs: t1Ms)
        reducer.apply(StreamEventPayload(eventType: "tool_result", toolUseId: "t-done", toolResultPreview: "ok"), nowMs: t1Ms)
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "live answer"), nowMs: t1Ms)

        // Stale snapshot from T0 claims interrupted, thinking still running, and t-done still active.
        let stale = StreamSnapshotPayload(
            partialText: "",
            thinkingText: "done",
            isThinking: true,
            awaitingModel: false,
            activeTools: [StreamSnapshotActiveTool(toolUseId: "t-done", toolName: "Read")],
            systemStatus: "interrupted",
            todos: []
        )
        reducer.applySnapshot(stale, requestedAt: t0, nowMs: t1Ms + 100)

        #expect(reducer.isStreaming == true)
        #expect(reducer.isInterrupted == false)
        #expect(reducer.isThinkingActive == false)
        #expect(reducer.steps.first(where: { $0.toolUseId == "t-done" })?.status == .done)

        // Even when no prior thinking step exists yet, a stale `isThinking: true` snapshot arriving
        // after live `text_delta` must insert thinking as `.done`, never stuck `.running`.
        var textOnlyReducer = StreamTurnReducer()
        textOnlyReducer.apply(StreamEventPayload(eventType: "text_delta", text: "already replying"), nowMs: t1Ms)
        textOnlyReducer.applySnapshot(stale, requestedAt: t0, nowMs: t1Ms + 100)
        #expect(textOnlyReducer.isThinkingActive == false)
        #expect(textOnlyReducer.steps.first(where: { $0.kind == .thinking })?.status == .done)
    }

    @Test("MessageAttachment contentDigest is deterministic 64-char hex without base64 decode mismatch")
    func attachmentDigestIsStableAndDistinct() {
        let a1 = MessageAttachment(type: "image", data: String(repeating: "QUJDRA==", count: 128), mimeType: "image/png")
        let a2 = MessageAttachment(type: "image", data: String(repeating: "QUJDRA==", count: 128), mimeType: "image/png")
        let b = MessageAttachment(type: "image", data: String(repeating: "WFlaVw==", count: 128), mimeType: "image/png")

        #expect(a1.contentDigest.count == 64)
        #expect(a1.contentDigest == a2.contentDigest)
        #expect(a1.contentDigest != b.contentDigest)
    }
}

extension ChatMessageSendKeyTests {
    private var todoSnapshot: StreamSnapshotPayload {
        StreamSnapshotPayload(todos: [
            TodoItem(id: "a", content: "First", status: "completed"),
            TodoItem(id: "b", content: "Second", status: "pending")
        ])
    }

    @Test func staleSnapshotCannotUndoLiveTodoClear() {
        var reducer = StreamTurnReducer()
        reducer.apply(StreamEventPayload(eventType: "todo_update", todos: todoSnapshot.todos), nowMs: 1000)
        #expect(reducer.todos == todoSnapshot.todos)
        reducer.apply(StreamEventPayload(eventType: "todo_update", todos: []), nowMs: 3000)
        for time in [2.0, 3.0] {
            reducer.applySnapshot(todoSnapshot, requestedAt: Date(timeIntervalSince1970: time))
            #expect(reducer.todos.isEmpty)
        }
    }

    @Test func snapshotBackfillsTodosBeforeFirstLiveTodoWrite() {
        var reducer = StreamTurnReducer()
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "live"), nowMs: 3000)
        reducer.applySnapshot(todoSnapshot, requestedAt: Date(timeIntervalSince1970: 2))
        #expect(reducer.todos == todoSnapshot.todos)
        #expect(reducer.partialText == "live")
    }

    @Test func newerTodoSnapshotSurvivesUnrelatedLiveDelta() {
        var reducer = StreamTurnReducer()
        reducer.apply(StreamEventPayload(eventType: "todo_update", todos: []), nowMs: 1000)
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "live"), nowMs: 3000)
        reducer.applySnapshot(todoSnapshot, requestedAt: Date(timeIntervalSince1970: 2))
        #expect(reducer.todos == todoSnapshot.todos)
    }

    @Test func resetAndFinishReleaseTodoFence() {
        for reset in [true, false] {
            var reducer = StreamTurnReducer()
            reducer.apply(StreamEventPayload(eventType: "todo_update", todos: []), nowMs: 3000)
            if reset { reducer.reset() } else { reducer.finish(at: 4000) }
            reducer.start()
            reducer.applySnapshot(todoSnapshot, requestedAt: Date(timeIntervalSince1970: 2))
            #expect(reducer.todos == todoSnapshot.todos)
        }
    }
}

extension ChatMessageSendKeyTests {
    @Test func reverseArrivalKeepsLatestTodoSnapshotIncludingClear() {
        let older = StreamSnapshotPayload(todos: [TodoItem(id: "old", content: "Older", status: "pending")])
        for accepted in [todoSnapshot, StreamSnapshotPayload(todos: [])] {
            var reducer = StreamTurnReducer()
            reducer.apply(StreamEventPayload(eventType: "todo_update", todos: older.todos), nowMs: 1000)
            reducer.apply(StreamEventPayload(eventType: "text_delta", text: "live"), nowMs: 4000)
            reducer.applySnapshot(accepted, requestedAt: Date(timeIntervalSince1970: 3))
            #expect(reducer.todos == accepted.todos)
            for time in [2.0, 3.0] {
                reducer.applySnapshot(older, requestedAt: Date(timeIntervalSince1970: time))
                #expect(reducer.todos == accepted.todos)
            }
            #expect(reducer.partialText == "live")
            reducer.applySnapshot(older, requestedAt: Date(timeIntervalSince1970: 5))
            #expect(reducer.todos == older.todos)
        }
    }

    @Test func undatedSnapshotRemainsAuthoritativeWithoutLoweringTodoFence() {
        var reducer = StreamTurnReducer()
        reducer.apply(StreamEventPayload(eventType: "todo_update", todos: []), nowMs: 3000)
        reducer.applySnapshot(todoSnapshot)
        #expect(reducer.todos == todoSnapshot.todos)
        reducer.applySnapshot(StreamSnapshotPayload(todos: []), requestedAt: Date(timeIntervalSince1970: 2))
        #expect(reducer.todos == todoSnapshot.todos)
    }

    @Test func initialTodoSnapshotFencesOlderBackfillUntilReset() {
        var reducer = StreamTurnReducer()
        let earlier = Date(timeIntervalSince1970: 2)
        reducer.applySnapshot(StreamSnapshotPayload(todos: []), requestedAt: Date(timeIntervalSince1970: 3))
        reducer.applySnapshot(todoSnapshot, requestedAt: earlier)
        #expect(reducer.todos.isEmpty)
        reducer.reset()
        reducer.applySnapshot(todoSnapshot, requestedAt: earlier)
        #expect(reducer.todos == todoSnapshot.todos)
        reducer.reset()
        reducer.applySnapshot(todoSnapshot)
        #expect(reducer.todos == todoSnapshot.todos)
    }
}
