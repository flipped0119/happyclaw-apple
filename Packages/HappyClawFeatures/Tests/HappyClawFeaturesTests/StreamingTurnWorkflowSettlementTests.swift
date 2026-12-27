import Foundation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

@MainActor
@Suite("StreamingTurnWorkflowSettlement")
struct StreamingTurnWorkflowSettlementTests {
    private let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s-wf-settle")

    private func makeScene() throws -> (AppStore, SceneSession, UserDefaults, String) {
        let suite = "streaming-workflow-settle-\(UUID().uuidString)"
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
        scene.selectedSessionId = "s-wf-settle"
        return (env.activeStore, scene, defaults, suite)
    }

    @Test("Delayed status:interrupted from old run A does not freeze newly started queued run B")
    func delayedInterruptFromOldRunDoesNotFreezeActiveQueuedRun() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-A"))
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-B"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-B",
                runId: "run-B",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-B", workflowName: "wf-B", summary: "Running B", status: "running")
            )
        ))

        // Delayed status:interrupted from older run A must be ignored
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "status", statusText: "interrupted", runId: "run-A")
        ))

        #expect(scene.activeReducer.isStreaming == true)
        #expect(scene.activeReducer.isInterrupted == false)
        #expect(scene.activeWorkflowRuns.first?.taskId == "wf-B")
        #expect(scene.activeWorkflowRuns.first?.status == "running")
    }

    @Test("agent_reply followed by authoritative failed new_message settles unfinished agents as failed while preserving done agents")
    func agentReplyThenFailedNewMessageSettlesUnfinishedAgents() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-ar"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-ar-1",
                runId: "run-ar",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-ar-1",
                    workflowName: "audit",
                    summary: "Running",
                    status: "running",
                    agents: [
                        WorkflowAgentSnapshot(index: 0, label: "a1", agentId: "ag-1", state: "done"),
                        WorkflowAgentSnapshot(index: 1, label: "a2", agentId: "ag-2", state: "running"),
                    ]
                )
            )
        ))
        store.handleSocketEvent(.agentReply(chatJid: key, text: "Finished", runId: "run-ar"))

        // Persisted message omits deliveryRunId (matches synthetic by content) with authoritative failed status
        let persisted = ChatMessage(
            id: "msg-ar-1",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "Finished",
            timestamp: "2026-12-28T00:10:00Z",
            isFromMe: true,
            workflowRuns: [
                WorkflowRunSnapshot(taskId: "wf-ar-1", workflowName: "audit", summary: "Failed", status: "failed", agents: []),
            ]
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: persisted))

        let landed = try #require(scene.activeMessages.last(where: { $0.id == "msg-ar-1" }))
        let agents = try #require(landed.workflowRuns?.first?.agents)
        #expect(landed.workflowRuns?.first?.status == "failed")
        #expect(agents.first(where: { $0.agentId == "ag-1" })?.state == "done")
        #expect(agents.first(where: { $0.agentId == "ag-2" })?.state == "failed")
    }

    @Test("Stale running workflow in terminal new_message never reopens a completed run")
    func staleRunningServerWorkflowDoesNotReopenCompletedRun() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-stale"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-stale-1",
                runId: "run-stale",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-stale-1",
                    workflowName: "audit",
                    summary: "Running",
                    status: "running",
                    agents: [WorkflowAgentSnapshot(index: 0, label: "a1", agentId: "ag-1", state: "running")]
                )
            )
        ))
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-stale"))

        let staleServerMsg = ChatMessage(
            id: "msg-stale-1",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "Done.",
            timestamp: "2026-12-28T00:11:00Z",
            isFromMe: true,
            deliveryRunId: "run-stale",
            workflowRuns: [
                WorkflowRunSnapshot(taskId: "wf-stale-1", workflowName: "audit", summary: "Stale", status: "running", agents: []),
            ]
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: staleServerMsg))

        let landed = try #require(scene.activeMessages.last(where: { $0.id == "msg-stale-1" }))
        #expect(landed.workflowRuns?.first?.status == "completed")
        #expect(landed.workflowRuns?.first?.agents.first?.state == "done")
    }

    @Test("run_finished followed by REST-only reconcileLatestMessagesPage settles unfinished agents to authoritative server failure")
    func restOnlyReconciliationAppliesAuthoritativeFailureToPreSettledAgents() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-rest"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-rest-1",
                runId: "run-rest",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-rest-1",
                    workflowName: "rest-audit",
                    summary: "Running",
                    status: "running",
                    agents: [
                        WorkflowAgentSnapshot(index: 0, label: "a1", agentId: "ag-1", state: "done"),
                        WorkflowAgentSnapshot(index: 1, label: "a2", agentId: "ag-2", state: "running"),
                    ]
                )
            )
        ))
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-rest"))

        let restMsg = ChatMessage(
            id: "msg-rest-1",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "REST failed.",
            timestamp: "2026-12-28T00:12:00Z",
            isFromMe: true,
            deliveryRunId: "run-rest",
            workflowRuns: [
                WorkflowRunSnapshot(taskId: "wf-rest-1", workflowName: "rest-audit", summary: "Failed", status: "failed", agents: []),
            ]
        )
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [restMsg], hasMore: false, for: key)

        let landed = try #require(scene.activeMessages.last(where: { $0.id == "msg-rest-1" }))
        let agents = try #require(landed.workflowRuns?.first?.agents)
        #expect(landed.workflowRuns?.first?.status == "failed")
        #expect(agents.first(where: { $0.agentId == "ag-1" })?.state == "done")
        #expect(agents.first(where: { $0.agentId == "ag-2" })?.state == "failed")
    }

    @Test("agent_error preserves captured frozen workflow cards even if legacy fallback already reset the reducer")
    func agentErrorPreservesFrozenWorkflowAfterLegacyReset() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-err-frozen"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-err-frozen",
                runId: "run-err-frozen",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-err-frozen", workflowName: "wf", summary: "Running", status: "running")
            )
        ))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "status", statusText: "interrupted", runId: "run-err-frozen")
        ))
        // Simulate legacy fallback clearing reducer before agent_error arrives
        var resetReducer = store.reducerBySessionKey[key] ?? StreamTurnReducer()
        resetReducer.reset()
        store.reducerBySessionKey[key] = resetReducer

        store.handleSocketEvent(.agentError(chatJid: key, message: "Runner terminated"))

        let failedMsg = try #require(scene.activeMessages.last)
        #expect(failedMsg.workflowRuns?.first?.taskId == "wf-err-frozen")
        #expect(failedMsg.workflowRuns?.first?.status == "stopped")
    }

    @Test("REST page with historical untagged message and system marker does not steal synthetic workflow cards")
    func restPageHistoricalAndSystemMarkerDoNotStealSyntheticWorkflows() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        let oldPersisted = ChatMessage(
            id: "msg-old-1",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "Old reply",
            timestamp: "2026-12-28T00:00:00Z",
            isFromMe: true
        )
        store.messagesBySessionKey[key] = [oldPersisted]

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-cur"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-cur-1",
                runId: "run-cur",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-cur-1",
                    workflowName: "cur-wf",
                    summary: "Running",
                    status: "running",
                    agents: [WorkflowAgentSnapshot(index: 0, label: "a1", agentId: "ag-1", state: "running")]
                )
            )
        ))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: "Current reply", runId: "run-cur")
        ))
        store.flushAllPendingStreamDeltas()
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-cur"))

        // REST page returns oldPersisted + system marker, NOT yet the new persisted reply
        let systemMarker = ChatMessage(
            id: "msg-sys-1",
            chatJid: key,
            sender: "__system__",
            senderName: "System",
            content: "query_interrupted",
            timestamp: "2026-12-28T00:01:00Z",
            isFromMe: true
        )
        SocketEventProjector(store: store).reconcileLatestMessagesPage(
            fresh: [oldPersisted, systemMarker],
            hasMore: false,
            for: key
        )

        #expect(scene.activeMessages.first(where: { $0.id == "msg-old-1" })?.workflowRuns == nil)
        #expect(scene.activeMessages.first(where: { $0.id == "msg-sys-1" })?.workflowRuns == nil)
        #expect(scene.activeMessages.first(where: { $0.id == "reply-run-cur" })?.workflowRuns?.first?.taskId == "wf-cur-1")
    }

    @Test("Untagged reply matching run A preserves active queued run B, and unobserved old runId interrupt is rejected")
    func untaggedReplyForRunAPreservesRunBAndUnobservedOldInterruptRejected() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-A"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: "Answer A", runId: "run-A")
        ))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-A",
                runId: "run-A",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-A", workflowName: "wf-A", summary: "A", status: "running")
            )
        ))
        store.flushAllPendingStreamDeltas()

        // Queued run B starts; run A becomes synthetic reply-run-A
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-B"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "tool_use_start", toolUseId: "tool-B", toolName: "Read", runId: "run-B")
        ))

        // Delayed status:interrupted with an unobserved old runId not in startedRunIdsBySessionKey must be ignored
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "status", statusText: "interrupted", runId: "run-ancient-unseen")
        ))
        #expect(scene.activeReducer.isStreaming == true)
        #expect(scene.activeReducer.isInterrupted == false)

        // Untagged persisted reply matching Answer A settles run A without resetting active run B
        let untaggedA = ChatMessage(
            id: "msg-A",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "Answer A",
            timestamp: "2026-12-28T00:15:00Z",
            isFromMe: true
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: untaggedA))

        #expect(store.activeRunIdBySessionKey[key] == "run-B")
        #expect(scene.activeReducer.isStreaming == true)
        #expect(scene.activeReducer.steps.contains { $0.toolUseId == "tool-B" })
        let landedA = try #require(scene.activeMessages.first(where: { $0.id == "msg-A" }))
        #expect(landedA.workflowRuns?.first?.taskId == "wf-A")
        #expect(landedA.steps?.contains { $0.toolUseId == "tool-B" } != true)

        // Conflicting workflow runIds on the same taskId do NOT match
        let oldExec = WorkflowRunSnapshot(taskId: "wf-same", runId: "exec-1", summary: "Old", status: "failed")
        let newExec = WorkflowRunSnapshot(taskId: "wf-same", runId: "exec-2", summary: "New", status: "running")
        #expect(WorkflowSubagentRunsView.matchingRun(for: newExec, in: [oldExec]) == nil)
    }

    @Test("Exact-ID replay never steals pending synthetic workflow, and deferred authoritative failure still updates unfinished agents")
    func exactIdReplayPreservesSyntheticAndDeferredAuthoritativeFailureCorrectsAgents() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        let oldPersisted = ChatMessage(
            id: "msg-existing-1",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "Earlier reply",
            timestamp: "2026-12-28T00:00:00Z",
            isFromMe: true
        )
        store.messagesBySessionKey[key] = [oldPersisted]

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-def"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-def-1",
                runId: "run-def",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-def-1",
                    workflowName: "deferred-audit",
                    summary: "Running",
                    status: "running",
                    agents: [
                        WorkflowAgentSnapshot(index: 0, label: "a1", agentId: "ag-1", state: "done"),
                        WorkflowAgentSnapshot(index: 1, label: "a2", agentId: "ag-2", state: "running"),
                    ]
                )
            )
        ))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: "Deferred reply", runId: "run-def")
        ))
        store.flushAllPendingStreamDeltas()
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-def"))

        // Replaying oldPersisted by exact ID must NOT strip or steal reply-run-def's workflows
        store.handleSocketEvent(.newMessage(chatJid: key, message: oldPersisted))
        #expect(scene.activeMessages.first(where: { $0.id == "msg-existing-1" })?.workflowRuns == nil)
        #expect(scene.activeMessages.first(where: { $0.id == "reply-run-def" })?.workflowRuns?.first?.taskId == "wf-def-1")

        // First REST replacement lands WITHOUT workflowRuns yet (provenance retained on persisted ID)
        let sparseFirst = ChatMessage(
            id: "msg-def-1",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "Deferred reply",
            timestamp: "2026-12-28T00:20:00Z",
            isFromMe: true,
            deliveryRunId: "run-def",
            workflowRuns: nil
        )
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [oldPersisted, sparseFirst], hasMore: false, for: key)
        #expect(scene.activeMessages.first(where: { $0.id == "msg-def-1" })?.workflowRuns?.first?.taskId == "wf-def-1")

        // Follow-up REST update supplies authoritative failed workflow with sparse agents
        let authoritativeSecond = sparseFirst.with {
            $0.workflowRuns = [
                WorkflowRunSnapshot(taskId: "wf-def-1", workflowName: "deferred-audit", summary: "Failed", status: "failed", agents: []),
            ]
        }
        SocketEventProjector(store: store).reconcileLatestMessagesPage(fresh: [oldPersisted, authoritativeSecond], hasMore: false, for: key)

        let updated = try #require(scene.activeMessages.first(where: { $0.id == "msg-def-1" }))
        let agents = try #require(updated.workflowRuns?.first?.agents)
        #expect(updated.workflowRuns?.first?.status == "failed")
        #expect(agents.first(where: { $0.agentId == "ag-1" })?.state == "done")
        #expect(agents.first(where: { $0.agentId == "ag-2" })?.state == "failed")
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
}
