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
}
