import Foundation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

@MainActor
@Suite("StreamingTurnWorkflowFrozen")
struct StreamingTurnWorkflowFrozenTests {
    private let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s-wf-frozen")

    private func makeScene() throws -> (AppStore, SceneSession, UserDefaults, String) {
        let suite = "streaming-workflow-frozen-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let env = AppEnvironment(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let scene = env.makeSceneSession()
        scene.selectedWorkspaceJid = "web:home"
        scene.selectedSessionId = "s-wf-frozen"
        return (env.activeStore, scene, defaults, suite)
    }

    @Test("Conflicting workflow identities protect synthetics sharing deliveryRunId/turnId, and untagged live run B survives delayed reply for synthetic A")
    func conflictingRunTurnIdsAndUntaggedLiveRunProtection() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. REST rows sharing deliveryRunId or turnId with conflicting workflow identities must NOT drop the synthetic
        let synWithRunAndTurn = ChatMessage(
            id: "reply-shared-rt", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Synthetic A", timestamp: "2026-12-28T02:00:00Z", isFromMe: true,
            turnId: "turn-shared", deliveryRunId: "run-shared",
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-syn-A", summary: "A", status: "completed")]
        )
        store.messagesBySessionKey[key] = [synWithRunAndTurn]
        store.syntheticReplyIdBySessionKey[key] = synWithRunAndTurn.id
        let restSameRunConflict = ChatMessage(
            id: "msg-same-run-conflict", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Other run", timestamp: "2026-12-28T02:01:00Z", isFromMe: true,
            deliveryRunId: "run-shared",
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-other-1", summary: "Other", status: "completed")]
        )
        let restSameTurnConflict = ChatMessage(
            id: "msg-same-turn-conflict", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Other turn", timestamp: "2026-12-28T02:02:00Z", isFromMe: true,
            turnId: "turn-shared",
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-other-2", summary: "Other", status: "completed")]
        )
        SocketEventProjector(store: store).reconcileLatestMessagesPage(
            fresh: [restSameRunConflict, restSameTurnConflict], hasMore: false, for: key
        )
        #expect(scene.activeMessages.contains(where: { $0.id == "reply-shared-rt" }))

        // 2. Untagged live run B (activeRunId == nil) stays streaming when delayed untagged OR tagged reply matching synthetic A arrives,
        //    and when an exact-ID replay carries conflicting workflow identities with identical text
        let synA = ChatMessage(
            id: "reply-prev-A", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Prev A", timestamp: "2026-12-28T02:03:00Z", isFromMe: true,
            deliveryRunId: "run-prev-A",
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-prev-A", summary: "Prev A", status: "completed")]
        )
        store.messagesBySessionKey[key] = [synA]
        store.syntheticReplyIdBySessionKey[key] = synA.id
        store.handleSocketEvent(.runStarted(chatJid: key, runId: nil))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: "Prev A")
        ))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-live-untagged-B", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-live-untagged-B", workflowName: "B", summary: "Live B", status: "running")
            )
        ))
        store.flushAllPendingStreamDeltas()
        let futureTs = HCISO8601.fractional.string(from: store.now().addingTimeInterval(5))
        let delayedTaggedA = ChatMessage(
            id: "msg-prev-A", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Prev A", timestamp: futureTs, isFromMe: true,
            deliveryRunId: "run-prev-A",
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-prev-A", summary: "Prev A", status: "completed")]
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: delayedTaggedA))
        #expect(scene.activeReducer.isStreaming == true)
        #expect(scene.activeWorkflowRuns.map(\.taskId) == ["wf-live-untagged-B"])
        #expect(scene.activeMessages.first(where: { $0.id == "msg-prev-A" })?.workflowRuns?.map(\.taskId) == ["wf-prev-A"])

        // Exact-ID replay of msg-prev-A with non-historical timestamp, identical text "Prev A", and conflicting workflow wf-prev-A
        let replayPrevA = ChatMessage(
            id: "msg-prev-A", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Prev A", timestamp: futureTs, isFromMe: true,
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-prev-A", summary: "Prev A", status: "completed")]
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: replayPrevA))
        #expect(scene.activeReducer.isStreaming == true)
        #expect(scene.activeWorkflowRuns.map(\.taskId) == ["wf-live-untagged-B"])

        // Delayed agent_reply and run_finished tagged with earlier run-prev-A must NOT consume untagged live run B
        store.handleSocketEvent(.agentReply(chatJid: key, text: "Prev A", runId: "run-prev-A"))
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-prev-A"))
        #expect(scene.activeReducer.isStreaming == true)
        #expect(scene.activeWorkflowRuns.map(\.taskId) == ["wf-live-untagged-B"])

        // Delayed new_message for a previously started run without synthetic/workflow metadata must NOT settle untagged live B
        store.startedRunIdsBySessionKey[key, default: []].append("run-older-no-syn")
        let delayedOlderNoWf = ChatMessage(
            id: "msg-older-no-wf", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Older no wf", timestamp: futureTs, isFromMe: true,
            deliveryRunId: "run-older-no-syn"
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: delayedOlderNoWf))
        #expect(scene.activeReducer.isStreaming == true)
        #expect(scene.activeWorkflowRuns.map(\.taskId) == ["wf-live-untagged-B"])
        #expect(scene.activeMessages.first(where: { $0.id == "msg-older-no-wf" })?.workflowRuns == nil)

        // Freeze untagged live B -> stale agent_reply for run-older-no-syn must NOT steal frozen B workflows,
        // and a subsequent untagged runStarted(nil) preserves frozen B's workflow card
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "status", statusText: "interrupted")
        ))
        store.handleSocketEvent(.agentReply(chatJid: key, text: "Stale A", runId: "run-older-no-syn"))
        #expect(scene.activeMessages.first(where: { $0.id == "reply-run-older-no-syn" })?.workflowRuns == nil)
        #expect(store.sharedData.frozenInterruptWorkflowRunsBySessionKey[key]?.runs.map(\.taskId) == ["wf-live-untagged-B"])

        store.handleSocketEvent(.runStarted(chatJid: key, runId: nil))
        #expect(scene.activeMessages.contains(where: { $0.workflowRuns?.first?.taskId == "wf-live-untagged-B" }))

        // 3. Tagged frozen turn A followed by untagged runStarted(nil) clears A's ownership so delayed A frames cannot consume B
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-tag-A"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-tag-A", runId: "run-tag-A", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-tag-A", workflowName: "A", summary: "A", status: "running")
            )
        ))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "status", statusText: "interrupted", runId: "run-tag-A")
        ))
        store.handleSocketEvent(.runStarted(chatJid: key, runId: nil))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-untag-B2", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-untag-B2", workflowName: "B2", summary: "B2", status: "running")
            )
        ))
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-tag-A"))
        #expect(scene.activeReducer.isStreaming == true)
        #expect(scene.activeWorkflowRuns.map(\.taskId) == ["wf-untag-B2"])

        // 4. REST-first tagged reply matching untagged live workflow B2 settles B2 cleanly on subsequent WS newMessage
        let restB2 = ChatMessage(
            id: "msg-rest-B2", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "B2 done", timestamp: futureTs, isFromMe: true,
            deliveryRunId: "run-server-B2",
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-untag-B2", workflowName: "B2", summary: "Done", status: "completed")]
        )
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [restB2], hasMore: false, for: key)
        store.handleSocketEvent(.newMessage(chatJid: key, message: restB2))
        #expect(scene.activeReducer.isStreaming == false)

        // 5. REST-first text-only tagged reply (no workflowRuns) settles untagged streaming text turn cleanly
        store.handleSocketEvent(.runStarted(chatJid: key, runId: nil))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "Plain text answer")))
        store.flushAllPendingStreamDeltas()
        let restTextOnly = ChatMessage(
            id: "msg-rest-text", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Plain text answer", timestamp: futureTs, isFromMe: true,
            deliveryRunId: "run-server-text"
        )
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [restB2, restTextOnly], hasMore: false, for: key)
        store.handleSocketEvent(.newMessage(chatJid: key, message: restTextOnly))
        #expect(scene.activeReducer.isStreaming == false)

        // 6. Repeated status:interrupted after legacy reset keeps frozen backup intact, and untagged start retains frozen text+steps
        store.handleSocketEvent(.runStarted(chatJid: key, runId: nil))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "Interrupted draft")))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "tool_use_start", toolUseId: "tool-int", toolName: "Read")))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-int-keep", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-int-keep", workflowName: "keep", summary: "Keep", status: "running")
            )
        ))
        store.flushAllPendingStreamDeltas()
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "status", statusText: "interrupted")))
        // Starting next untagged turn retains frozen draft text, steps, and workflow card
        store.handleSocketEvent(.runStarted(chatJid: key, runId: nil))
        let promotedInterrupted = try #require(scene.activeMessages.last(where: { $0.workflowRuns?.first?.taskId == "wf-int-keep" }))
        #expect(promotedInterrupted.content == "Interrupted draft")
        #expect(promotedInterrupted.steps?.contains { $0.toolUseId == "tool-int" } == true)

        // 7. Starting a new run clears stale unmatchedAssistantMessageId, repeated "Done" creates its own synthetic,
        //    and a REST refresh containing only the older "Done" row preserves the workflow-bearing synthetic
        let olderGeneric = ChatMessage(
            id: "msg-older-done", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Done", timestamp: futureTs, isFromMe: true
        )
        store.messagesBySessionKey[key] = [olderGeneric]
        store.unmatchedAssistantMessageIdBySessionKey[key] = olderGeneric.id
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-new-done"))
        #expect(store.unmatchedAssistantMessageIdBySessionKey[key] == nil)
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "Done", runId: "run-new-done")))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-new-done", runId: "run-new-done", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-new-done", workflowName: "new", summary: "New", status: "running")
            )
        ))
        store.flushAllPendingStreamDeltas()
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-new-done"))
        #expect(scene.activeMessages.first(where: { $0.id == "msg-older-done" })?.workflowRuns == nil)
        #expect(scene.activeMessages.first(where: { $0.id == "reply-run-new-done" })?.workflowRuns?.first?.taskId == "wf-new-done")
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [olderGeneric], hasMore: false, for: key)
        #expect(scene.activeMessages.first(where: { $0.id == "reply-run-new-done" })?.workflowRuns?.first?.taskId == "wf-new-done")

        // 8. Reconnect active_run_snapshot + running stream_snapshot revives synthetically stopped workflow while keeping genuinely done agents
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-revive"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-revive", runId: "run-revive", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-revive", workflowName: "revive", summary: "Working", status: "running",
                    agents: [
                        WorkflowAgentSnapshot(index: 0, label: "a1", agentId: "ag-1", state: "done"),
                        WorkflowAgentSnapshot(index: 1, label: "a2", agentId: "ag-2", state: "running"),
                    ]
                )
            )
        ))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "status", statusText: "interrupted", runId: "run-revive")))
        #expect(scene.activeWorkflowRuns.first?.status == "stopped")
        store.handleSocketEvent(.activeRunSnapshot(
            runs: [ActiveRunEntry(chatJid: key, runId: "run-revive", startedAt: futureTs)],
            queuedChatJids: [], usageLimitWaits: []
        ))
        // Establish deterministic reconnect timestamp so sparse events advance `workflowHasNewerLiveWrite == true`
        store.sharedData.lastWebSocketConnectedAt = store.now().addingTimeInterval(-1)
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "task_updated", taskId: "wf-revive", summary: "Reconnected", runId: "run-revive")
        ))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "task_progress", taskId: "wf-revive", summary: "Progressing", runId: "run-revive")
        ))
        store.handleSocketEvent(.streamSnapshot(
            chatJid: key, runId: "run-revive",
            snapshot: StreamSnapshotPayload(
                taskStates: [
                    StreamSnapshotTaskState(
                        id: "wf-revive", title: "Revive", status: "running", taskType: "local_workflow",
                        workflowRun: WorkflowRunSnapshot(
                            taskId: "wf-revive", workflowName: "revive", summary: "Still working", status: "running",
                            agents: [WorkflowAgentSnapshot(index: 1, label: "a2", agentId: "ag-2", state: "running")]
                        )
                    ),
                ]
            )
        ))
        #expect(scene.activeWorkflowRuns.first?.status == "running")
        #expect(scene.activeWorkflowRuns.first?.completedAt == nil)
        #expect(scene.activeWorkflowRuns.first?.agents.first(where: { $0.agentId == "ag-1" })?.state == "done")
        #expect(scene.activeWorkflowRuns.first?.agents.first(where: { $0.agentId == "ag-2" })?.state == "running")
        #expect(scene.activeWorkflowRuns.first?.agents.first(where: { $0.agentId == "ag-2" })?.completedAt == nil)

        // Synthetic stop followed by sparse update + authoritative completed notification replaces inferred agent state
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "status", statusText: "interrupted", runId: "run-revive")))
        store.handleSocketEvent(.activeRunSnapshot(
            runs: [ActiveRunEntry(chatJid: key, runId: "run-revive", startedAt: futureTs)],
            queuedChatJids: [], usageLimitWaits: []
        ))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "task_notification", taskId: "wf-revive", taskStatus: "completed", summary: "All done", runId: "run-revive")
        ))
        #expect(scene.activeWorkflowRuns.first?.status == "completed")
        #expect(scene.activeWorkflowRuns.first?.agents.first(where: { $0.agentId == "ag-2" })?.state == "done")

        // Legacy fallback reset followed by same-run active_run_snapshot restores frozen backup into reducer before clearing
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-restore-bk"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-restore-bk", runId: "run-restore-bk", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-restore-bk", workflowName: "bk", summary: "Working", status: "running")
            )
        ))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "status", statusText: "interrupted", runId: "run-restore-bk")))
        var cleared = store.reducerBySessionKey[key] ?? StreamTurnReducer()
        cleared.reset()
        store.reducerBySessionKey[key] = cleared
        store.handleSocketEvent(.activeRunSnapshot(
            runs: [ActiveRunEntry(chatJid: key, runId: "run-restore-bk", startedAt: futureTs)],
            queuedChatJids: [], usageLimitWaits: []
        ))
        #expect(scene.activeWorkflowRuns.map(\.taskId) == ["wf-restore-bk"])

        // 9. Text-only synthetic A ("Done") + active workflow run B receiving untagged "Done" carrying B's workflow
        //    settles B cleanly and keeps A untouched
        let textOnlySynA = ChatMessage(
            id: "reply-text-A", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Done", timestamp: futureTs, isFromMe: true, deliveryRunId: "run-text-A"
        )
        store.messagesBySessionKey[key] = [textOnlySynA]
        store.syntheticReplyIdBySessionKey[key] = textOnlySynA.id
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-wf-B-same-text"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-B-same-text", runId: "run-wf-B-same-text", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-B-same-text", workflowName: "B", summary: "B", status: "running")
            )
        ))
        let untaggedBWithSameText = ChatMessage(
            id: "msg-B-same-text", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Done", timestamp: futureTs, isFromMe: true,
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-B-same-text", workflowName: "B", summary: "B done", status: "completed")]
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: untaggedBWithSameText))
        #expect(scene.activeReducer.isStreaming == false)
        let keptSynA = try #require(scene.activeMessages.first(where: { $0.id == "reply-text-A" }))
        #expect(keptSynA.deliveryRunId == "run-text-A")
        #expect(keptSynA.workflowRuns == nil)
        let landedSameTextB = try #require(scene.activeMessages.first(where: { $0.id == "msg-B-same-text" }))
        #expect(landedSameTextB.deliveryRunId == "run-wf-B-same-text")
        #expect(landedSameTextB.workflowRuns?.map(\.taskId) == ["wf-B-same-text"])

        // 10. REST-first variant: text-only synthetic A ("Done") + active workflow run C receiving untagged REST "Done"
        //     carrying C's workflow preserves A untouched and settles C cleanly on subsequent WS replay
        store.messagesBySessionKey[key] = [textOnlySynA]
        store.syntheticReplyIdBySessionKey[key] = textOnlySynA.id
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-wf-C-rest"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-C-rest", runId: "run-wf-C-rest", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-C-rest", workflowName: "C", summary: "C", status: "running")
            )
        ))
        let restCWithSameText = ChatMessage(
            id: "msg-C-rest-same-text", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Done", timestamp: futureTs, isFromMe: true,
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-C-rest", workflowName: "C", summary: "C done", status: "completed")]
        )
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [restCWithSameText], hasMore: false, for: key)
        let keptSynAAfterRest = try #require(scene.activeMessages.first(where: { $0.id == "reply-text-A" }))
        #expect(keptSynAAfterRest.deliveryRunId == "run-text-A")
        #expect(keptSynAAfterRest.workflowRuns == nil)
        // Subsequent SPARSE WS replay (omitting workflowRuns) still inherits active deliveryRunId onto persisted row
        let sparseWsC = restCWithSameText.with { $0.workflowRuns = nil }
        store.handleSocketEvent(.newMessage(chatJid: key, message: sparseWsC))
        #expect(scene.activeReducer.isStreaming == false)
        let landedRestC = try #require(scene.activeMessages.first(where: { $0.id == "msg-C-rest-same-text" }))
        #expect(landedRestC.deliveryRunId == "run-wf-C-rest")
        #expect(landedRestC.workflowRuns?.map(\.taskId) == ["wf-C-rest"])

        // 11. Frozen backup ownership after legacy reducer reset prevents REST page from attaching frozen workflow to text-only synthetic A
        store.messagesBySessionKey[key] = [textOnlySynA]
        store.syntheticReplyIdBySessionKey[key] = textOnlySynA.id
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-wf-D-frozen"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-D-frozen", runId: "run-wf-D-frozen", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-D-frozen", workflowName: "D", summary: "D", status: "running")
            )
        ))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "status", statusText: "interrupted", runId: "run-wf-D-frozen")))
        store.handleSocketEvent(.activeRunSnapshot(runs: [], queuedChatJids: [key], usageLimitWaits: []))
        var legacyResetD = store.reducerBySessionKey[key] ?? StreamTurnReducer()
        legacyResetD.reset()
        store.reducerBySessionKey[key] = legacyResetD
        let restDFrozen = ChatMessage(
            id: "msg-D-frozen", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Done", timestamp: futureTs, isFromMe: true,
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-D-frozen", workflowName: "D", summary: "Stopped", status: "stopped")]
        )
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [restDFrozen], hasMore: false, for: key)
        let synAAfterFrozenRest = try #require(scene.activeMessages.first(where: { $0.id == "reply-text-A" }))
        #expect(synAAfterFrozenRest.workflowRuns == nil)
        #expect(scene.activeMessages.first(where: { $0.id == "msg-D-frozen" })?.workflowRuns?.map(\.taskId) == ["wf-D-frozen"])
        // Late delta for frozen run-wf-D-frozen after queued-only snapshot + legacy reset must NOT resurrect the reducer
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: "late resurrection", runId: "run-wf-D-frozen")
        ))
        store.flushAllPendingStreamDeltas()
        #expect(scene.activeReducer.partialText.isEmpty)

        // Subsequent sparse WS replay with empty deliveryRunId ("") still consumes frozen backup and inherits runId
        store.handleSocketEvent(.newMessage(chatJid: key, message: restDFrozen.with { $0.workflowRuns = nil; $0.deliveryRunId = "" }))
        #expect(scene.activeMessages.first(where: { $0.id == "msg-D-frozen" })?.deliveryRunId == "run-wf-D-frozen")
        #expect(store.sharedData.frozenInterruptWorkflowRunsBySessionKey[key] == nil)

        // Legacy fallback calling reconcileAgentReply(runId: nil) inherits frozen backup's runId
        store.sharedData.frozenInterruptWorkflowRunsBySessionKey[key] = (
            runId: "run-frozen-id-carry",
            runs: [WorkflowRunSnapshot(taskId: "wf-carry", summary: "Stopped", status: "stopped")]
        )
        let carriedId = SocketEventProjector(store: store).reconcileAgentReply(
            chatJid: key, text: "Partial", runId: nil, steps: nil
        )
        #expect(carriedId == "reply-run-frozen-id-carry")
        #expect(scene.activeMessages.first(where: { $0.id == "reply-run-frozen-id-carry" })?.deliveryRunId == "run-frozen-id-carry")

        // 12. Untagged frozen workflow B is protected from a delayed sparse reply matching earlier synthetic A's turnId
        let synTurnA = ChatMessage(
            id: "reply-turn-A", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Turn A", timestamp: futureTs, isFromMe: true, turnId: "turn-A-only"
        )
        store.messagesBySessionKey[key] = [synTurnA]
        store.syntheticReplyIdBySessionKey[key] = synTurnA.id
        store.handleSocketEvent(.runStarted(chatJid: key, runId: nil))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-untagged-frozen-B", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-untagged-frozen-B", workflowName: "B", summary: "B", status: "running")
            )
        ))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "status", statusText: "interrupted")))
        let delayedSparseTurnA = ChatMessage(
            id: "msg-turn-A", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Turn A", timestamp: futureTs, isFromMe: true, turnId: "turn-A-only"
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: delayedSparseTurnA))
        #expect(scene.activeReducer.isInterrupted == true)
        #expect(scene.activeWorkflowRuns.map(\.taskId) == ["wf-untagged-frozen-B"])
        #expect(scene.activeMessages.first(where: { $0.id == "msg-turn-A" })?.workflowRuns == nil)
    }

    @Test("Empty runId on repeated status:interrupted and interrupted stream_snapshot preserves and normalizes frozen backup ownership")
    func emptyRunIdPreservesAndNormalizesFrozenBackup() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        let futureTs = HCISO8601.fractional.string(from: store.now().addingTimeInterval(5))

        // 1. Repeated status:interrupted with empty runId ("") after legacy reset keeps frozen backup intact
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-empty-int"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-empty-int", runId: "run-empty-int", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-empty-int", workflowName: "empty-int", summary: "Running", status: "running")
            )
        ))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "status", statusText: "interrupted", runId: "run-empty-int")))
        var reset = store.reducerBySessionKey[key] ?? StreamTurnReducer()
        reset.reset()
        store.reducerBySessionKey[key] = reset
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "status", statusText: "interrupted", runId: "")))
        #expect(store.sharedData.frozenInterruptWorkflowRunsBySessionKey[key]?.runs.map(\.taskId) == ["wf-empty-int"])

        // 2. Interrupted stream_snapshot with empty runId ("") normalizes to active runId so tagged settlement consumes backup
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-snap-empty"))
        store.handleSocketEvent(.streamSnapshot(
            chatJid: key,
            runId: "",
            snapshot: StreamSnapshotPayload(
                systemStatus: "interrupted",
                taskStates: [
                    StreamSnapshotTaskState(
                        id: "wf-snap-empty", title: "Snap", status: "stopped", taskType: "local_workflow",
                        workflowRun: WorkflowRunSnapshot(taskId: "wf-snap-empty", workflowName: "snap", summary: "Stopped", status: "stopped")
                    ),
                ]
            )
        ))
        #expect(store.sharedData.frozenInterruptWorkflowRunsBySessionKey[key]?.runId == "run-snap-empty")
        var resetSnap = store.reducerBySessionKey[key] ?? StreamTurnReducer()
        resetSnap.reset()
        store.reducerBySessionKey[key] = resetSnap
        let taggedSettlement = ChatMessage(
            id: "msg-snap-empty", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Interrupted", timestamp: futureTs, isFromMe: true,
            deliveryRunId: "run-snap-empty", sourceKind: "interrupt_partial"
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: taggedSettlement))
        #expect(scene.activeMessages.first(where: { $0.id == "msg-snap-empty" })?.workflowRuns?.map(\.taskId) == ["wf-snap-empty"])
        #expect(store.sharedData.frozenInterruptWorkflowRunsBySessionKey[key] == nil)

        // 3. Untagged workflow adopting its first runId on status:interrupted fences subsequent same-run deltas
        store.handleSocketEvent(.runStarted(chatJid: key, runId: nil))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-adopt-int", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-adopt-int", workflowName: "adopt-int", summary: "Running", status: "running")
            )
        ))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "status", statusText: "interrupted", runId: "run-adopted-int")
        ))
        #expect(store.sharedData.frozenInterruptWorkflowRunsBySessionKey[key]?.runId == "run-adopted-int")
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: "late after adopt", runId: "run-adopted-int")
        ))
        store.flushAllPendingStreamDeltas()
        #expect(scene.activeReducer.isInterrupted == true)
        #expect(scene.activeReducer.isStreaming == false)
        #expect(scene.activeReducer.partialText.isEmpty)

        // 4. Tagged text-only settlement ("Done") for active workflow B does NOT replace untagged synthetic A ("Done")
        let untaggedSynA = ChatMessage(
            id: "reply-untagged-A", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Done", timestamp: futureTs, isFromMe: true
        )
        store.messagesBySessionKey[key] = [untaggedSynA]
        store.syntheticReplyIdBySessionKey[key] = untaggedSynA.id
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-tagged-B"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-tagged-B", runId: "run-tagged-B", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-tagged-B", workflowName: "B", summary: "B", status: "running")
            )
        ))
        let taggedTextOnlyB = ChatMessage(
            id: "msg-tagged-B", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Done", timestamp: futureTs, isFromMe: true, deliveryRunId: "run-tagged-B"
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: taggedTextOnlyB))
        let preservedUntaggedA = try #require(scene.activeMessages.first(where: { $0.id == "reply-untagged-A" }))
        #expect(preservedUntaggedA.workflowRuns == nil)
        let settledTaggedB = try #require(scene.activeMessages.first(where: { $0.id == "msg-tagged-B" }))
        #expect(settledTaggedB.deliveryRunId == "run-tagged-B")
        #expect(settledTaggedB.workflowRuns?.map(\.taskId) == ["wf-tagged-B"])

        // 5. Same-run agent_reply -> new_message still replaces reply-B while keeping foreign untagged synthetic A intact,
        //    and REST-first tagged text-only reply for active run C also preserves foreign untagged synthetic A
        store.messagesBySessionKey[key] = [untaggedSynA]
        store.syntheticReplyIdBySessionKey[key] = untaggedSynA.id
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-ar-B"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-ar-B", runId: "run-ar-B", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-ar-B", workflowName: "B", summary: "B", status: "running")
            )
        ))
        store.handleSocketEvent(.agentReply(chatJid: key, text: "Done", runId: "run-ar-B"))
        let taggedMsgArB = ChatMessage(
            id: "msg-ar-B", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Done", timestamp: futureTs, isFromMe: true, deliveryRunId: "run-ar-B"
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: taggedMsgArB))
        #expect(scene.activeMessages.contains(where: { $0.id == "reply-untagged-A" }))
        #expect(!scene.activeMessages.contains(where: { $0.id == "reply-run-ar-B" }))
        #expect(scene.activeMessages.first(where: { $0.id == "msg-ar-B" })?.workflowRuns?.map(\.taskId) == ["wf-ar-B"])

        // REST-first tagged text-only "Done" for active workflow C preserves untagged synthetic A ("Done")
        store.messagesBySessionKey[key] = [untaggedSynA]
        store.syntheticReplyIdBySessionKey[key] = untaggedSynA.id
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-rest-text-C"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-rest-text-C", runId: "run-rest-text-C", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-rest-text-C", workflowName: "C", summary: "C", status: "running")
            )
        ))
        let restTaggedTextC = ChatMessage(
            id: "msg-rest-text-C", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Done", timestamp: futureTs, isFromMe: true, deliveryRunId: "run-rest-text-C"
        )
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [restTaggedTextC], hasMore: false, for: key)
        let keptRestUntaggedA = try #require(scene.activeMessages.first(where: { $0.id == "reply-untagged-A" }))
        #expect(keptRestUntaggedA.workflowRuns == nil)
        #expect(scene.activeMessages.contains(where: { $0.id == "msg-rest-text-C" }))

        // Post-settlement REST refresh containing already-persisted msg-rest-text-C still keeps coexisting reply-untagged-A
        store.handleSocketEvent(.newMessage(chatJid: key, message: restTaggedTextC))
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [restTaggedTextC], hasMore: false, for: key)
        #expect(try #require(scene.activeMessages.first(where: { $0.id == "reply-untagged-A" })).workflowRuns == nil)

        // One newly persisted REST row replacing workflow synthetic B ("Done") must NOT also suppress unrelated synthetic A ("Done")
        let synWorkflowB = ChatMessage(
            id: "reply-wf-B-only", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Done", timestamp: futureTs, isFromMe: true,
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-single-claim", summary: "B", status: "completed")]
        )
        store.messagesBySessionKey[key] = [untaggedSynA, synWorkflowB]
        store.syntheticReplyIdBySessionKey[key] = untaggedSynA.id
        let persistedForB = ChatMessage(
            id: "msg-single-claim-B", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Done", timestamp: futureTs, isFromMe: true,
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-single-claim", summary: "B done", status: "completed")]
        )
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [persistedForB], hasMore: false, for: key)
        #expect(scene.activeMessages.contains(where: { $0.id == "reply-untagged-A" }))
        #expect(!scene.activeMessages.contains(where: { $0.id == "reply-wf-B-only" }))
        #expect(scene.activeMessages.first(where: { $0.id == "msg-single-claim-B" })?.workflowRuns?.map(\.taskId) == ["wf-single-claim"])
    }
}
