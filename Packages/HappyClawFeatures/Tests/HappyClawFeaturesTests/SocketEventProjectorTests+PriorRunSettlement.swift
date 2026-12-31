import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

extension SocketEventProjectorTests {
    private func priorRunReply(
        _ id: String,
        run: String? = nil,
        content: String = "answer",
        timestamp: String = "2026-12-01T12:00:00Z",
        kind: String = "sdk_final",
        workflowRuns: [WorkflowRunSnapshot]? = nil
    ) -> ChatMessage {
        ChatMessage(
            id: id,
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: content,
            timestamp: timestamp,
            isFromMe: true,
            deliveryRunId: run,
            sourceKind: kind,
            workflowRuns: workflowRuns
        )
    }

    private func streamDraft(_ projector: SocketEventProjector, run: String?, text: String = "draft") {
        projector.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: run))
        projector.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: text, runId: run)
        ))
    }

    @Test func unconfirmedSingletonSyntheticReplacementPreservesPriorRunProtection() throws {
        // 1. Unrelated older untagged row replacing synthetic via singleton fallback on an unconfirmed
        //    REST page must NOT consume run-1's unsettled token.
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)
        streamDraft(projector, run: "run-1", text: "streamed run 1")
        projector.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-1"))
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["reply-run-1"])
        #expect(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == ["run-1"])

        let olderUnrelated = priorRunReply(
            "old-hist",
            run: nil,
            content: "unrelated older history",
            timestamp: "2026-11-01T00:00:00Z"
        )
        projector.reconcileLatestMessagesPage(fresh: [olderUnrelated], hasMore: false, for: key)
        #expect(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == ["run-1"])

        streamDraft(projector, run: "run-2", text: "draft-2")
        let lateRun1 = priorRunReply("late-run-1", run: nil, content: "streamed run 1", timestamp: "2026-12-01T12:01:00Z")
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: lateRun1))
        #expect(store.activeRunIdBySessionKey[key] == "run-2")
        #expect(store.reducerBySessionKey[key]?.isStreaming == true)
        #expect(store.reducerBySessionKey[key]?.partialText == "draft-2")
        #expect(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == nil)

        let finalRun2 = priorRunReply("final-run-2", run: nil, content: "final run 2", timestamp: "2026-12-01T12:02:00Z")
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: finalRun2))
        #expect(store.activeRunIdBySessionKey[key] == nil)
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)

        // 2. Reliable content match on an initial unconfirmed page DOES settle run-1's token.
        let store2 = try makeStore()
        let projector2 = SocketEventProjector(store: store2)
        streamDraft(projector2, run: "run-a", text: "exact streamed reply")
        projector2.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-a"))
        let exactPersisted = priorRunReply("msg-a", run: nil, content: "exact streamed reply")
        projector2.reconcileLatestMessagesPage(fresh: [exactPersisted], hasMore: false, for: key)
        #expect(store2.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == nil)
        streamDraft(projector2, run: "run-b", text: "draft-b")
        projector2.applyCommittedSocketEvent(.newMessage(chatJid: key, message: priorRunReply("msg-b", run: nil, content: "final b")))
        #expect(store2.activeRunIdBySessionKey[key] == nil)
        #expect(store2.reducerBySessionKey[key]?.isStreaming == false)
    }

    @Test func restFirstUnresolvedTerminalSettlesPriorRunOnFirstWSConfirmationOnly() throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)

        // Seed confirmed history before run-1 so we can also test arbitrary historical WS replays.
        let histOld = priorRunReply("hist-old", run: nil, content: "earlier history", timestamp: "2026-11-01T00:00:00Z")
        projector.reconcileLatestMessagesPage(fresh: [histOld], hasMore: false, for: key)

        // Syntheticless run-1 finishes, then run-2 starts.
        projector.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        projector.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-1"))
        streamDraft(projector, run: "run-2", text: "draft-2")

        // Post-completion REST returns run-1's untagged terminal BEFORE its WS frame while run-2 is active.
        let restRun1 = priorRunReply("msg-run-1", run: nil, content: "run 1 reply", timestamp: "2026-12-01T12:01:00Z")
        projector.reconcileLatestMessagesPage(fresh: [histOld, restRun1], hasMore: false, for: key)
        #expect(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == ["run-1"])

        // An arbitrary historical WS replay must NOT consume run-1's token.
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: histOld))
        #expect(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == ["run-1"])
        #expect(store.activeRunIdBySessionKey[key] == "run-2")
        #expect(store.reducerBySessionKey[key]?.isStreaming == true)

        // First WS confirmation of REST-first `msg-run-1` settles run-1's token without resetting run-2.
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: restRun1))
        #expect(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == nil)
        #expect(store.activeRunIdBySessionKey[key] == "run-2")
        #expect(store.reducerBySessionKey[key]?.isStreaming == true)

        // Legitimate untagged run-2 terminal now settles run-2 cleanly.
        let wsRun2 = priorRunReply("msg-run-2", run: nil, content: "run 2 reply", timestamp: "2026-12-01T12:02:00Z")
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: wsRun2))
        #expect(store.activeRunIdBySessionKey[key] == nil)
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)

        // A second duplicate WS replay of `msg-run-1` must NOT consume a later run-3's unsettled token.
        projector.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-3"))
        projector.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-3"))
        streamDraft(projector, run: "run-4", text: "draft-4")
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: restRun1))
        #expect(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == ["run-3"])
        #expect(store.activeRunIdBySessionKey[key] == "run-4")
        #expect(store.reducerBySessionKey[key]?.isStreaming == true)
    }

    @Test(arguments: ["sdk_final", "interrupt_partial"])
    func untaggedActiveStreamSettlesOnPositiveWorkflowOwnershipIncludingInterruptPartial(sourceKind: String) throws {
        let store = try makeStore()
        defer { store.cancelInterruptFallback(for: key) }
        let projector = SocketEventProjector(store: store)

        // Run-1 finishes syntheticless, leaving an unsettled prior-run token.
        projector.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        projector.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-1"))
        #expect(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == ["run-1"])

        // Run-2 starts WITHOUT a server runId and emits a live workflow.
        projector.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: nil))
        projector.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-untagged-2",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-untagged-2",
                    workflowName: "wf2",
                    summary: "Running 2",
                    status: "running"
                )
            )
        ))
        if sourceKind == "interrupt_partial" {
            projector.applyCommittedSocketEvent(.streamEvent(
                chatJid: key,
                payload: StreamEventPayload(eventType: "status", statusText: "interrupted")
            ))
            #expect(store.reducerBySessionKey[key]?.isInterrupted == true)
        }

        // Untagged terminal carrying the matching active workflow MUST settle run-2 without consuming run-1's token.
        let run2Terminal = priorRunReply(
            "msg-wf-2",
            run: nil,
            content: sourceKind == "interrupt_partial" ? "partial 2" : "done 2",
            kind: sourceKind,
            workflowRuns: [
                WorkflowRunSnapshot(
                    taskId: "wf-untagged-2",
                    workflowName: "wf2",
                    summary: "Finished 2",
                    status: sourceKind == "interrupt_partial" ? "stopped" : "completed"
                ),
            ]
        )
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: run2Terminal))
        #expect(store.runnerStates[key] == "idle")
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)
        #expect(store.reducerBySessionKey[key]?.isInterrupted == false)
        #expect(store.messagesBySessionKey[key]?.first(where: { $0.id == "msg-wf-2" })?.workflowRuns?.first?.taskId == "wf-untagged-2")
        // Run-1's unsettled token must NOT have been consumed by run-2's own workflow-matched terminal.
        #expect(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == ["run-1"])

        // Run-1's protection still blocks its delayed untagged terminal from resetting run-3.
        streamDraft(projector, run: "run-3", text: "draft-3")
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: priorRunReply("late-run-1", run: nil)))
        #expect(store.activeRunIdBySessionKey[key] == "run-3")
        #expect(store.reducerBySessionKey[key]?.isStreaming == true)
        #expect(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == nil)
    }

    @Test(arguments: ["finish", "idleSnapshot"])
    func reconcileAgentReplyReturnsPersistedIdWhenMergedAndAvoidsStaleSentinel(transition: String) throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)

        // Direct return-value check on `.mergedIntoUnmatched`.
        let persisted = priorRunReply(
            "srv-merged-1",
            run: nil,
            content: "already persisted",
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-merge-1", workflowName: "wf", summary: "Done", status: "completed")]
        )
        store.messagesBySessionKey[key] = [persisted]
        store.unmatchedAssistantMessageIdBySessionKey[key] = persisted.id
        let returnedId = projector.reconcileAgentReply(
            chatJid: key,
            text: "already persisted",
            runId: nil,
            steps: nil,
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-merge-1", workflowName: "wf", summary: "Rich", status: "completed")]
        )
        #expect(returnedId == "srv-merged-1")

        // End-to-end untagged run whose workflow-matched persisted row already arrived via REST before finish/idleSnapshot
        // must NOT leave a stale untagged unsettled token blocking the next run.
        let store2 = try makeStore()
        let projector2 = SocketEventProjector(store: store2)
        projector2.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: nil))
        projector2.applyCommittedSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-rest-untagged",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-rest-untagged", workflowName: "wf", summary: "Live", status: "running")
            )
        ))
        let restPersisted = priorRunReply(
            "srv-rest-untagged",
            run: nil,
            content: "rest answer",
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-rest-untagged", workflowName: "wf", summary: "Done", status: "completed")]
        )
        projector2.reconcileLatestMessagesPage(fresh: [restPersisted], hasMore: false, for: key)

        if transition == "finish" {
            projector2.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: nil))
        } else {
            projector2.applyCommittedSocketEvent(.activeRunSnapshot(runs: [], queuedChatJids: []))
        }
        #expect(store2.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == nil)

        streamDraft(projector2, run: "run-next", text: "draft-next")
        projector2.applyCommittedSocketEvent(.newMessage(chatJid: key, message: priorRunReply("srv-next", run: nil, content: "next final")))
        #expect(store2.activeRunIdBySessionKey[key] == nil)
        #expect(store2.reducerBySessionKey[key]?.isStreaming == false)
    }

    @Test func unconfirmedInitialRESTHistoryReplayDoesNotConsumePriorRunProtection() throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)

        // Syntheticless run-1 finishes before any server-confirmed history exists, then run-2 starts.
        projector.applyCommittedSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        projector.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-1"))
        streamDraft(projector, run: "run-2", text: "draft-2")

        // Initial unconfirmed REST page loads older history while run-2 is active.
        let oldHist = priorRunReply("old-hist-1", run: nil, content: "ancient reply", timestamp: "2026-11-01T00:00:00Z")
        projector.reconcileLatestMessagesPage(fresh: [oldHist], hasMore: false, for: key)
        #expect(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == ["run-1"])
        #expect(store.sharedData.threadLedger.restFirstUnresolvedTerminalIdsBySessionKey[key] == nil)

        // Replaying the historical row over WS must NOT consume run-1's unsettled token.
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: oldHist))
        #expect(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == ["run-1"])
        #expect(store.activeRunIdBySessionKey[key] == "run-2")
        #expect(store.reducerBySessionKey[key]?.isStreaming == true)

        // Delayed untagged run-1 reply is now still blocked from resetting run-2 and consumes run-1's token.
        let lateRun1 = priorRunReply("late-run-1", run: nil, content: "run 1 reply", timestamp: "2026-12-01T12:01:00Z")
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: lateRun1))
        #expect(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == nil)
        #expect(store.activeRunIdBySessionKey[key] == "run-2")
        #expect(store.reducerBySessionKey[key]?.isStreaming == true)

        // Legitimate untagged run-2 terminal now settles run-2 cleanly.
        let finalRun2 = priorRunReply("final-run-2", run: nil, content: "run 2 reply", timestamp: "2026-12-01T12:02:00Z")
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: finalRun2))
        #expect(store.activeRunIdBySessionKey[key] == nil)
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)
    }

    @Test func interveningUserMessageReleasesPriorSyntheticTokenForUntaggedReplies() throws {
        let store = try makeStore()
        let projector = SocketEventProjector(store: store)

        // Run-1 streams a synthetic reply and finishes before its persisted terminal arrives.
        streamDraft(projector, run: "run-1", text: "streamed run 1")
        projector.applyCommittedSocketEvent(.runFinished(chatJid: key, runId: "run-1"))
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["reply-run-1"])
        #expect(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == ["run-1"])

        // User sends a follow-up message before run-1's persisted terminal arrives, placing reply-run-1
        // before the last user row (outside matchingSyntheticReplyIndex's candidate window).
        let userMsg = ChatMessage(
            id: "user-2",
            chatJid: key,
            sender: "user",
            senderName: "User",
            content: "next question",
            timestamp: "2026-12-01T12:00:30Z",
            isFromMe: false
        )
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: userMsg))
        streamDraft(projector, run: "run-2", text: "draft-2")

        // Run-1's delayed untagged terminal arrives: it cannot match reply-run-1 past user-2,
        // so it must release run-1's token without resetting run-2.
        let lateRun1 = priorRunReply("late-run-1", run: nil, content: "streamed run 1", timestamp: "2026-12-01T12:01:00Z")
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: lateRun1))
        #expect(store.sharedData.threadLedger.unsettledPriorRunIdsBySessionKey[key] == nil)
        #expect(store.activeRunIdBySessionKey[key] == "run-2")
        #expect(store.reducerBySessionKey[key]?.isStreaming == true)

        // Run-2's legitimate untagged terminal must then settle run-2 instead of staying stuck streaming.
        let finalRun2 = priorRunReply("final-run-2", run: nil, content: "final run 2", timestamp: "2026-12-01T12:02:00Z")
        projector.applyCommittedSocketEvent(.newMessage(chatJid: key, message: finalRun2))
        #expect(store.activeRunIdBySessionKey[key] == nil)
        #expect(store.reducerBySessionKey[key]?.isStreaming == false)
    }
}
