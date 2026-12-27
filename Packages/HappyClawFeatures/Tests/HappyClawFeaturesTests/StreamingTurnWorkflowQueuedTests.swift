import Foundation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

@MainActor
@Suite("StreamingTurnWorkflowQueued")
struct StreamingTurnWorkflowQueuedTests {
    private let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s-wf-queued")

    private func makeScene() throws -> (AppStore, SceneSession, UserDefaults, String) {
        let suite = "streaming-workflow-queued-\(UUID().uuidString)"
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
        scene.selectedSessionId = "s-wf-queued"
        return (env.activeStore, scene, defaults, suite)
    }

    @Test("Queued run B untagged reply settles B without stealing A, multi-workflow provenance stays independent, and tagged system markers do not drop synthetics")
    func queuedRunBSettlementMultiWorkflowProvenanceAndTaggedSystemMarker() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Queued run A pending synthetic + active run B receiving unrelated untagged reply settles B, keeps A intact
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-A"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: "Answer A", runId: "run-A")
        ))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-A", runId: "run-A", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-A", workflowName: "wf-A", summary: "A", status: "running")
            )
        ))
        store.flushAllPendingStreamDeltas()

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-B"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-B", runId: "run-B", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-B", workflowName: "wf-B", summary: "B", status: "running")
            )
        ))
        let untaggedB = ChatMessage(
            id: "msg-B", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Completely different answer B", timestamp: "2026-12-28T00:30:00Z", isFromMe: true
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: untaggedB))
        #expect(scene.activeMessages.first(where: { $0.id == "reply-run-A" })?.workflowRuns?.first?.taskId == "wf-A")
        #expect(scene.activeMessages.first(where: { $0.id == "msg-B" })?.workflowRuns?.first?.taskId == "wf-B")
        #expect(scene.activeReducer.isStreaming == false)

        // 2. Tagged REST system marker carrying synthetic's deliveryRunId must NOT drop reply-run-A
        let taggedSystemMarker = ChatMessage(
            id: "msg-sys-tagged", chatJid: key, sender: "__system__", senderName: "System",
            content: "query_interrupted", timestamp: "2026-12-28T00:31:00Z", isFromMe: true,
            deliveryRunId: "run-A"
        )
        SocketEventProjector(store: store).reconcileLatestMessagesPage(
            fresh: [untaggedB, taggedSystemMarker], hasMore: false, for: key
        )
        #expect(scene.activeMessages.contains(where: { $0.id == "reply-run-A" }))

        // 3. Multi-workflow independent provenance: pass 1 fails A, pass 2 fails B -> BOTH remain failed
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-multi"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-M1", runId: "run-multi", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-M1", workflowName: "M1", summary: "M1", status: "running", startTime: 1_760_000_000_000)
            )
        ))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-M2", runId: "run-multi", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-M2", workflowName: "M2", summary: "M2", status: "running", startTime: 1_760_000_000_000)
            )
        ))
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-multi"))

        let pass1 = ChatMessage(
            id: "msg-multi", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Multi done", timestamp: "2026-12-28T00:32:00Z", isFromMe: true,
            deliveryRunId: "run-multi",
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-M1", workflowName: "M1", summary: "M1 failed", status: "failed")]
        )
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [untaggedB, pass1], hasMore: false, for: key)
        let afterPass1 = try #require(scene.activeMessages.first(where: { $0.id == "msg-multi" }))
        #expect(afterPass1.workflowRuns?.first(where: { $0.taskId == "wf-M1" })?.status == "failed")
        let m2CompletedAtPass1 = afterPass1.workflowRuns?.first(where: { $0.taskId == "wf-M2" })?.completedAt

        let pass2 = pass1.with {
            $0.workflowRuns = [WorkflowRunSnapshot(taskId: "wf-M2", workflowName: "M2", summary: "M2 failed", status: "failed")]
        }
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [untaggedB, pass2], hasMore: false, for: key)
        let afterPass2 = try #require(scene.activeMessages.first(where: { $0.id == "msg-multi" }))
        #expect(afterPass2.workflowRuns?.first(where: { $0.taskId == "wf-M1" })?.status == "failed")
        #expect(afterPass2.workflowRuns?.first(where: { $0.taskId == "wf-M2" })?.status == "failed")
        #expect(m2CompletedAtPass1 != nil)
    }

    @Test("REST-first queued reply does not steal pending synthetic A, and REST-first authoritative failure survives sparse WS replay")
    func restFirstQueuedIsolationAndAuthoritativeOutcomePreservation() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        // Pending synthetic A + active run B
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-A"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: "Answer A", runId: "run-A")
        ))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-A", runId: "run-A", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-A", workflowName: "wf-A", summary: "A", status: "running")
            )
        ))
        store.flushAllPendingStreamDeltas()

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-B"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-B", runId: "run-B", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-B", workflowName: "wf-B", summary: "B", status: "running",
                    agents: [WorkflowAgentSnapshot(index: 0, label: "b1", agentId: "bg-1", state: "running")]
                )
            )
        ))

        // REST delivers B's unrelated untagged workflow-only reply BEFORE WS new_message -> must NOT steal A!
        let restB = ChatMessage(
            id: "msg-rest-B", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "", timestamp: "2026-12-28T00:40:00Z", isFromMe: true,
            workflowRuns: [
                WorkflowRunSnapshot(taskId: "wf-B", workflowName: "wf-B", summary: "B failed", status: "failed", agents: []),
            ]
        )
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [restB], hasMore: false, for: key)
        #expect(scene.activeMessages.first(where: { $0.id == "reply-run-A" })?.workflowRuns?.first?.taskId == "wf-A")

        // Subsequent sparse WS new_message for exact ID msg-rest-B settles B and preserves REST-first failure
        let sparseWsB = ChatMessage(
            id: "msg-rest-B", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "", timestamp: "2026-12-28T00:40:00Z", isFromMe: true, workflowRuns: nil
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: sparseWsB))
        #expect(scene.activeReducer.isStreaming == false)
        let landedB = try #require(scene.activeMessages.first(where: { $0.id == "msg-rest-B" }))
        #expect(landedB.workflowRuns?.first?.status == "failed")
        #expect(landedB.workflowRuns?.first?.agents.first?.state == "failed")
    }

    @Test("Delayed workflow-only reply matches synthetic A, REST-first before run_finished enriches persisted row, and queued-only reconnect isolates runs")
    func workflowOnlyMatchingRestBeforeRunFinishedAndQueuedReconnectIsolation() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Workflow-only run A + queued run B: delayed untagged workflow-only new_message for A settles A, keeps B running
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-wfa"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-only-A", runId: "run-wfa", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-only-A", workflowName: "wf-A", summary: "A", status: "running")
            )
        ))
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-wfb"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-only-B", runId: "run-wfb", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-only-B", workflowName: "wf-B", summary: "B", status: "running")
            )
        ))
        let delayedA = ChatMessage(
            id: "msg-wfa", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "", timestamp: "2026-12-28T00:45:00Z", isFromMe: true,
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-only-A", workflowName: "wf-A", summary: "Done A", status: "completed")]
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: delayedA))
        #expect(scene.activeReducer.isStreaming == true)
        #expect(scene.activeWorkflowRuns.first?.taskId == "wf-only-B")
        #expect(scene.activeMessages.contains(where: { $0.id == "msg-wfa" }))
        #expect(!scene.activeMessages.contains(where: { $0.id == "reply-run-wfa" }))

        // 2. Queued-only active_run_snapshot followed by run-wfc isolates run-wfb's workflows onto reply-run-wfb
        store.handleSocketEvent(.activeRunSnapshot(runs: [], queuedChatJids: [key], usageLimitWaits: []))
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-wfc"))
        #expect(scene.activeWorkflowRuns.isEmpty)
        #expect(scene.activeMessages.first(where: { $0.id == "reply-run-wfb" })?.workflowRuns?.first?.taskId == "wf-only-B")

        // 3. REST-first inserts persisted row (with turnId != deliveryRunId) BEFORE run_finished -> run_finished enriches persisted row directly
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-only-C", runId: "run-wfc", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-only-C", workflowName: "wf-C", summary: "C", status: "running",
                    phases: [WorkflowPhaseSnapshot(index: 0, title: "Scan", detail: "Rich live phase")]
                )
            )
        ))
        let restFirstC = ChatMessage(
            id: "msg-wfc", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "", timestamp: "2026-12-28T00:50:00Z", isFromMe: true,
            turnId: "input-c", deliveryRunId: "run-wfc",
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-only-C", workflowName: "wf-C", summary: "Done C", status: "completed")]
        )
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [delayedA, restFirstC], hasMore: false, for: key)
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-wfc"))
        let enrichedC = try #require(scene.activeMessages.first(where: { $0.id == "msg-wfc" }))
        #expect(enrichedC.workflowRuns?.first?.phases.first?.detail == "Rich live phase")
        #expect(!scene.activeMessages.contains(where: { $0.id == "reply-run-wfc" }))
    }

    @Test("Late real runId adoption keeps untagged live workflow intact, queued reconnect preserves ownership for delayed replies, and REST-first prefers exact deliveryRunId")
    func lateRunIdAdoptionQueuedDelayedReplyAndExactDeliveryMatch() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Untagged start (runId == nil) + workflow followed by first real runId adopts it without resetting
        store.handleSocketEvent(.runStarted(chatJid: key, runId: nil))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-adopt", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-adopt", workflowName: "adopt", summary: "Working", status: "running")
            )
        ))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: "Adopted", runId: "run-real-1")
        ))
        store.flushAllPendingStreamDeltas()
        #expect(scene.activeWorkflowRuns.first?.taskId == "wf-adopt")
        #expect(!scene.activeMessages.contains(where: { $0.id.hasPrefix("reply-") }))

        // 2. Queued-only reconnect snapshot followed by delayed reply for earlier synthetic A keeps B streaming
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-real-2"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-real-2", runId: "run-real-2", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-real-2", workflowName: "wf2", summary: "Run 2", status: "running")
            )
        ))
        store.handleSocketEvent(.activeRunSnapshot(runs: [], queuedChatJids: [key], usageLimitWaits: []))
        // Retained reducer owner (run-real-2) still accepts its own tagged workflow progress AND fences delayed run-real-1 terminal frames
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_progress", taskId: "wf-real-2", summary: "Run 2 progressed", runId: "run-real-2"
            )
        ))
        #expect(scene.activeWorkflowRuns.first?.summary == "Run 2 progressed")
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-real-1"))
        #expect(scene.activeReducer.isStreaming == true)
        #expect(scene.activeWorkflowRuns.first?.taskId == "wf-real-2")

        let delayedReal1 = ChatMessage(
            id: "msg-real-1", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Adopted", timestamp: "2026-12-28T00:55:00Z", isFromMe: true
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: delayedReal1))
        #expect(scene.activeReducer.isStreaming == true)
        #expect(scene.activeWorkflowRuns.first?.taskId == "wf-real-2")
        #expect(scene.activeMessages.first(where: { $0.id == "msg-real-1" })?.workflowRuns?.first?.taskId == "wf-adopt")

        // Queued-only snapshot followed by idle snapshot preserves retained owner runId on synthetic reply
        store.handleSocketEvent(.activeRunSnapshot(runs: [], queuedChatJids: [], usageLimitWaits: []))
        #expect(scene.activeMessages.first(where: { $0.id == "reply-run-real-2" })?.workflowRuns?.first?.taskId == "wf-real-2")

        // 3. REST-first settlement prefers exact deliveryRunId match even when unmatchedAssistantMessageId points to an untagged same-text row
        let taggedExact = ChatMessage(
            id: "msg-exact", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Same text", timestamp: "2026-12-28T01:00:00Z", isFromMe: true,
            deliveryRunId: "run-exact"
        )
        let untaggedLater = ChatMessage(
            id: "msg-untagged", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Same text", timestamp: "2026-12-28T01:00:01Z", isFromMe: true
        )
        let reconciled = ChatMessageReconciler.reconcileAgentReply(
            chatJid: key, text: "Same text", runId: "run-exact", steps: nil,
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-exact", summary: "Done", status: "completed")],
            into: [taggedExact, untaggedLater], unmatchedAssistantMessageId: "msg-untagged"
        )
        #expect(reconciled.messages.first(where: { $0.id == "msg-exact" })?.workflowRuns?.first?.taskId == "wf-exact")
        #expect(reconciled.messages.first(where: { $0.id == "msg-untagged" })?.workflowRuns == nil)

        // 4. Ambiguous workflow matches among two pending synthetics sharing taskId are rejected
        let syn1 = ChatMessage(
            id: "reply-ambig-1", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "", timestamp: "2026-12-28T01:01:00Z", isFromMe: true,
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-shared", summary: "1", status: "completed")]
        )
        let syn2 = ChatMessage(
            id: "reply-ambig-2", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "", timestamp: "2026-12-28T01:02:00Z", isFromMe: true,
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-shared", summary: "2", status: "completed")]
        )
        let ambigIncoming = ChatMessage(
            id: "msg-ambig", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "", timestamp: "2026-12-28T01:03:00Z", isFromMe: true,
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-shared", summary: "Done", status: "completed")]
        )
        #expect(ChatMessageReconciler.matchingSyntheticReplyIndex(for: ambigIncoming, in: [syn1, syn2], allowSingletonFallback: false) == nil)

        // 5. Repeated tagged deltas do not evict prior run history, and late tagged deltas do not restart a frozen interrupted turn
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-keep-A"))
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-keep-B"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-keep-B", runId: "run-keep-B", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-keep-B", workflowName: "wfB", summary: "B", status: "running")
            )
        ))
        for i in 0..<10 {
            store.handleSocketEvent(.streamEvent(
                chatJid: key,
                payload: StreamEventPayload(eventType: "task_progress", taskId: "wf-keep-B", summary: "step \(i)", runId: "run-keep-B")
            ))
        }
        // Delayed frame with observable workflow effect from run-keep-A must STILL be rejected after 10 run-keep-B frames
        #expect(store.startedRunIdsBySessionKey[key]?.contains("run-keep-A") == true)
        #expect(store.activeRunIdBySessionKey[key] == "run-keep-B")
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start", taskId: "wf-old-A", runId: "run-keep-A", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-old-A", workflowName: "stale", summary: "stale", status: "running")
            )
        ))
        #expect(scene.activeWorkflowRuns.map(\.taskId) == ["wf-keep-B"])
        #expect(store.activeRunIdBySessionKey[key] == "run-keep-B")

        // Interrupt run-keep-B, receive queued-only snapshot, then late same-run delta, old run-keep-A runFinished,
        // and untagged REST reply for B must preserve frozen B ownership and NOT replace an earlier synthetic A
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "status", statusText: "interrupted", runId: "run-keep-B")
        ))
        store.handleSocketEvent(.activeRunSnapshot(runs: [], queuedChatJids: [key], usageLimitWaits: []))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: "late delta", runId: "run-keep-B")
        ))
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-keep-A"))
        #expect(scene.activeReducer.isInterrupted == true)
        #expect(scene.activeReducer.isStreaming == false)
        #expect(scene.activeWorkflowRuns.first?.taskId == "wf-keep-B")
        #expect(scene.activeWorkflowRuns.first?.status == "stopped")

        // REST reconciliation with pending synthetic A while B owns frozen reducer must NOT steal or drop A
        let synKeepA = ChatMessage(
            id: "reply-keep-A", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Done", timestamp: "2026-12-28T01:05:00Z", isFromMe: true,
            deliveryRunId: "run-keep-A",
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-keep-A", summary: "A", status: "completed")]
        )
        store.messagesBySessionKey[key] = [synKeepA]
        store.syntheticReplyIdBySessionKey[key] = synKeepA.id
        let restUntaggedB = ChatMessage(
            id: "msg-rest-keep-B", chatJid: key, sender: "assistant", senderName: "HappyClaw",
            content: "Done", timestamp: "2026-12-28T01:06:00Z", isFromMe: true,
            workflowRuns: [WorkflowRunSnapshot(taskId: "wf-keep-B", summary: "B", status: "stopped")]
        )
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [restUntaggedB], hasMore: false, for: key)
        #expect(scene.activeMessages.first(where: { $0.id == "reply-keep-A" })?.workflowRuns?.first?.taskId == "wf-keep-A")
        #expect(scene.activeMessages.first(where: { $0.id == "msg-rest-keep-B" })?.workflowRuns?.map(\.taskId) == ["wf-keep-B"])

        // Even with NO active reducer (singleton fallback enabled), conflicting workflow identities refuse replacement
        #expect(ChatMessageReconciler.matchingSyntheticReplyIndex(
            for: restUntaggedB, in: [synKeepA], allowSingletonFallback: true
        ) == nil)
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
}
