import Foundation
import Observation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

@MainActor
@Suite("StreamingTurnWorkflowWiring")
struct StreamingTurnWorkflowWiringTests {
    private let key = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s-wf")

    private func makeScene() throws -> (AppStore, SceneSession, UserDefaults, String) {
        let suite = "streaming-workflow-wiring-\(UUID().uuidString)"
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
        scene.selectedSessionId = "s-wf"
        return (env.activeStore, scene, defaults, suite)
    }

    private func invalidates(_ read: () -> Void, by mutate: () -> Void) -> Bool {
        let fired = ObservationFlag()
        withObservationTracking(read) { fired.set() }
        mutate()
        return fired.value
    }

    @Test("LiveTurnCell exposes narrow workflowRuns slice isolated from text/thinking deltas and background sessions")
    func liveTurnCellWorkflowRunsSliceAndIsolation() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        let initialRun = WorkflowRunSnapshot(
            taskId: "wf-live-1",
            runId: "run-wf-1",
            workflowName: "audit-suite",
            summary: "Scanning codebase",
            status: "running",
            toolUseId: "toolu_wf_1",
            phases: [WorkflowPhaseSnapshot(index: 0, title: "Scan")],
            agents: [WorkflowAgentSnapshot(index: 0, label: "scan:bugs", phaseTitle: "Scan", state: "running")]
        )

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-1"))
        #expect(invalidates({ _ = scene.activeWorkflowRuns }, by: {
            store.handleSocketEvent(.streamEvent(
                chatJid: key,
                payload: StreamEventPayload(
                    eventType: "task_start",
                    taskId: "wf-live-1",
                    runId: "run-1",
                    taskType: "local_workflow",
                    workflowName: "audit-suite",
                    workflowRun: initialRun
                )
            ))
        }))
        #expect(scene.activeWorkflowRuns.count == 1)
        #expect(scene.activeWorkflowRuns.first?.taskId == "wf-live-1")

        // Unrelated text_delta & thinking_delta must NOT invalidate activeWorkflowRuns
        #expect(!invalidates({ _ = scene.activeWorkflowRuns }, by: {
            store.handleSocketEvent(.streamEvent(
                chatJid: key,
                payload: StreamEventPayload(eventType: "text_delta", text: "Streaming reply...", runId: "run-1")
            ))
            store.flushAllPendingStreamDeltas()
        }))
        #expect(!invalidates({ _ = scene.activeWorkflowRuns }, by: {
            store.handleSocketEvent(.streamEvent(
                chatJid: key,
                payload: StreamEventPayload(eventType: "thinking_start", runId: "run-1")
            ))
            store.handleSocketEvent(.streamEvent(
                chatJid: key,
                payload: StreamEventPayload(eventType: "thinking_delta", text: "Thinking...", runId: "run-1")
            ))
            store.flushAllPendingStreamDeltas()
        }))

        // Background session workflow events must NOT invalidate active session's activeWorkflowRuns
        let bgKey = SessionAddress.runtimeJid(workspaceJid: "web:home", sessionId: "s-bg")
        #expect(!invalidates({ _ = scene.activeWorkflowRuns }, by: {
            store.handleSocketEvent(.runStarted(chatJid: bgKey, runId: "run-bg"))
            store.handleSocketEvent(.streamEvent(
                chatJid: bgKey,
                payload: StreamEventPayload(
                    eventType: "task_start",
                    taskId: "wf-bg-1",
                    runId: "run-bg",
                    taskType: "local_workflow",
                    workflowName: "bg-wf"
                )
            ))
        }))

        // Adding a second workflow agent updates both activeWorkflowRuns and scrollDelta
        let expandedRun = WorkflowRunSnapshot(
            taskId: "wf-live-1",
            runId: "run-wf-1",
            workflowName: "audit-suite",
            summary: "Verifying findings",
            status: "running",
            toolUseId: "toolu_wf_1",
            phases: [WorkflowPhaseSnapshot(index: 0, title: "Scan")],
            agents: [
                WorkflowAgentSnapshot(index: 0, label: "scan:bugs", phaseTitle: "Scan", state: "done"),
                WorkflowAgentSnapshot(index: 1, label: "verify:bugs", phaseTitle: "Scan", state: "running"),
            ]
        )
        #expect(invalidates({ _ = scene.activeLiveTurnDelta }, by: {
            store.handleSocketEvent(.streamEvent(
                chatJid: key,
                payload: StreamEventPayload(
                    eventType: "task_progress",
                    taskId: "wf-live-1",
                    runId: "run-1",
                    workflowRun: expandedRun
                )
            ))
        }))
        #expect(scene.activeWorkflowRuns.first?.agents.count == 2)
    }

    @Test("StreamingTurnRow filters duplicate workflow .task steps while keeping regular tasks and tools")
    func streamingTurnRowWorkflowTaskDeduplication() {
        var reducer = StreamTurnReducer()
        reducer.start(startedAt: Date(timeIntervalSince1970: 100))

        // 1. Regular tool step -> must be kept
        reducer.apply(
            StreamEventPayload(eventType: "tool_use_start", toolUseId: "tool-1", toolName: "Read"),
            nowMs: 100_100
        )
        // 2. Workflow task -> becomes native workflowRun AND appends a .task step -> .task must be deduplicated
        reducer.apply(
            StreamEventPayload(
                eventType: "task_start",
                toolUseId: "toolu_wf_dup",
                taskId: "wf-dup-1",
                taskType: "local_workflow",
                workflowName: "review-changes",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-dup-1",
                    workflowName: "review-changes",
                    summary: "Reviewing",
                    status: "running",
                    toolUseId: "toolu_wf_dup"
                )
            ),
            nowMs: 100_200
        )
        // 3. Non-workflow subagent .task -> must be kept
        reducer.apply(
            StreamEventPayload(
                eventType: "task_start",
                taskId: "subagent-regular-1",
                taskDescription: "Explore codebase"
            ),
            nowMs: 100_300
        )
        // 4. Thinking step -> excluded from nonThinkingSteps
        reducer.apply(
            StreamEventPayload(eventType: "thinking_start"),
            nowMs: 100_400
        )

        #expect(reducer.workflowRunTaskIds == ["wf-dup-1"])
        #expect(reducer.steps.contains { $0.kind == .task && $0.taskId == "wf-dup-1" })

        let row = StreamingTurnRow(reducer: reducer)
        #expect(row.workflowRuns.map(\.taskId) == ["wf-dup-1"])

        let visible = StreamingTurnRow.visibleNonThinkingSteps(
            from: reducer.steps,
            workflowRuns: row.workflowRuns,
            workflowRunTaskIds: reducer.workflowRunTaskIds
        )
        #expect(visible.count == 2)
        #expect(visible.contains { $0.kind == .tool && $0.toolUseId == "tool-1" })
        #expect(visible.contains { $0.kind == .task && $0.taskId == "subagent-regular-1" })
        #expect(!visible.contains { $0.kind == .task && $0.taskId == "wf-dup-1" })
    }

    @Test("Live-to-settled message handoff merges workflow runs via HCWorkflowProjection without flicker or metadata loss")
    func liveToSettledWorkflowMergeHandoff() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        let liveRun = WorkflowRunSnapshot(
            taskId: "wf-handoff-1",
            runId: "run-handoff",
            workflowName: "security-audit",
            summary: "Checking files",
            status: "running",
            startTime: 1_760_000_000_000,
            toolUseId: "toolu_handoff",
            phases: [WorkflowPhaseSnapshot(index: 0, title: "Scan", detail: "Static pass")],
            agents: [
                WorkflowAgentSnapshot(
                    index: 0,
                    label: "sec-1",
                    phaseTitle: "Scan",
                    agentId: "ag-sec-1",
                    model: "opus",
                    fallbackModel: "sonnet",
                    state: "running",
                    attempt: 2,
                    promptPreview: "Check auth boundaries"
                ),
            ]
        )

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-h1"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-handoff-1",
                runId: "run-h1",
                taskType: "local_workflow",
                workflowName: "security-audit",
                workflowRun: liveRun
            )
        ))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "text_delta", text: "Audit done.", runId: "run-h1")
        ))
        store.flushAllPendingStreamDeltas()

        // Persisted server new_message arrives with terminal but sparser workflowRun
        let settledRun = WorkflowRunSnapshot(
            taskId: "wf-handoff-1",
            runId: "run-handoff",
            workflowName: "security-audit",
            summary: "Completed audit",
            status: "completed",
            completedAt: 1_760_000_015_000,
            durationMs: 15_000,
            agents: [
                WorkflowAgentSnapshot(
                    index: 0,
                    label: "sec-1",
                    phaseTitle: "Scan",
                    agentId: "ag-sec-1",
                    model: "opus",
                    state: "done",
                    resultPreview: "0 issues"
                ),
            ]
        )
        let persisted = ChatMessage(
            id: "msg-settled-1",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "Audit done.",
            timestamp: "2026-12-28T00:01:00Z",
            isFromMe: true,
            deliveryRunId: "run-h1",
            workflowRuns: [settledRun]
        )

        store.handleSocketEvent(.newMessage(chatJid: key, message: persisted))

        // Live slice is reset while persisted message retains merged terminal workflow + live metadata
        #expect(scene.activeWorkflowRuns.isEmpty)
        let landed = try #require(scene.activeMessages.last(where: { $0.id == "msg-settled-1" }))
        let landedRun = try #require(landed.workflowRuns?.first)
        #expect(landedRun.status == "completed")
        #expect(landedRun.startTime == 1_760_000_000_000)
        #expect(landedRun.completedAt == 1_760_000_015_000)
        #expect(landedRun.toolUseId == "toolu_handoff")
        #expect(landedRun.phases.first?.detail == "Static pass")
        let landedAgent = try #require(landedRun.agents.first)
        #expect(landedAgent.state == "done")
        #expect(landedAgent.fallbackModel == "sonnet")
        #expect(landedAgent.attempt == 2)
        #expect(landedAgent.promptPreview == "Check auth boundaries")
        #expect(landedAgent.resultPreview == "0 issues")
    }
}
