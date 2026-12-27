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

    @Test("agent_error settles unfinished workflows as failed while preserving already-completed workflows")
    func agentErrorSettlesUnfinishedWorkflowsAsFailed() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-err"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-done-before-err",
                runId: "run-err",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-done-before-err",
                    workflowName: "precheck",
                    summary: "Done",
                    status: "completed",
                    agents: [WorkflowAgentSnapshot(index: 0, label: "c1", state: "done")]
                )
            )
        ))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-running-on-err",
                runId: "run-err",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-running-on-err",
                    workflowName: "main-audit",
                    summary: "In flight",
                    status: "running",
                    agents: [WorkflowAgentSnapshot(index: 0, label: "w1", state: "running")]
                )
            )
        ))

        store.handleSocketEvent(.agentError(chatJid: key, message: "Upstream provider crashed"))

        let failedMsg = try #require(scene.activeMessages.last)
        let runs = try #require(failedMsg.workflowRuns)
        #expect(runs.count == 2)
        #expect(runs[0].status == "completed")
        #expect(runs[0].agents.first?.state == "done")
        #expect(runs[1].status == "failed")
        #expect(runs[1].agents.first?.state == "failed")
    }

    @Test("Tool-only provisional workflow step stays deduplicated before and after canonical taskId promotion")
    func toolOnlyProvisionalWorkflowStepDeduplication() {
        var reducer = StreamTurnReducer()
        reducer.start(startedAt: Date(timeIntervalSince1970: 100))
        reducer.apply(
            StreamEventPayload(
                eventType: "task_start",
                toolUseId: "toolu_prov_7",
                taskType: "local_workflow",
                workflowName: "provisional-wf"
            ),
            nowMs: 100_100
        )

        let beforeVisible = StreamingTurnRow.visibleNonThinkingSteps(
            from: reducer.steps,
            workflowRuns: reducer.workflowRuns,
            workflowRunTaskIds: reducer.workflowRunTaskIds
        )
        #expect(beforeVisible.isEmpty)

        // Promote provisional toolUseId to canonical taskId
        reducer.apply(
            StreamEventPayload(
                eventType: "task_progress",
                toolUseId: "toolu_prov_7",
                taskId: "wf-canon-7",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-canon-7",
                    workflowName: "provisional-wf",
                    summary: "Running",
                    status: "running",
                    toolUseId: "toolu_prov_7"
                )
            ),
            nowMs: 100_200
        )

        let afterVisible = StreamingTurnRow.visibleNonThinkingSteps(
            from: reducer.steps,
            workflowRuns: reducer.workflowRuns,
            workflowRunTaskIds: reducer.workflowRunTaskIds
        )
        #expect(afterVisible.isEmpty)
    }

    @Test("Synthetic reply created by run_finished merges cleanly with server new_message sharing toolUseId")
    func syntheticToPersistedProvisionalToolUseIdHandoff() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-syn"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                toolUseId: "toolu_syn_1",
                runId: "run-syn",
                taskType: "local_workflow",
                workflowName: "syn-wf",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "toolu_syn_1",
                    workflowName: "syn-wf",
                    summary: "Running",
                    status: "running",
                    toolUseId: "toolu_syn_1",
                    phases: [WorkflowPhaseSnapshot(index: 0, title: "Scan", detail: "Full scan")]
                )
            )
        ))
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-syn"))

        // Synthetic reply holds the settled workflow without waiting for text
        let synthetic = try #require(scene.activeMessages.last(where: { $0.id == "reply-run-syn" }))
        #expect(synthetic.workflowRuns?.count == 1)
        #expect(synthetic.workflowRuns?.first?.status == "completed")

        // Server persisted message lands with canonical taskId + matching toolUseId
        let persisted = ChatMessage(
            id: "msg-server-syn",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "Workflow completed.",
            timestamp: "2026-12-28T00:05:00Z",
            isFromMe: true,
            deliveryRunId: "run-syn",
            workflowRuns: [
                WorkflowRunSnapshot(
                    taskId: "wf-canonical-syn",
                    runId: "run-id-syn",
                    workflowName: "syn-wf",
                    summary: "Done",
                    status: "completed",
                    toolUseId: "toolu_syn_1"
                ),
            ]
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: persisted))

        let finalMsg = try #require(scene.activeMessages.last(where: { $0.id == "msg-server-syn" }))
        #expect(finalMsg.workflowRuns?.count == 1)
        #expect(finalMsg.workflowRuns?.first?.taskId == "wf-canonical-syn")
        #expect(finalMsg.workflowRuns?.first?.phases.first?.detail == "Full scan")
    }

    @Test("Interrupt fallback promotes frozen workflow-only turn when interrupt_partial is missed")
    func interruptFallbackPreservesWorkflowOnlyTurn() async throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-int"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-int-1",
                runId: "run-int",
                taskType: "local_workflow",
                workflowName: "interrupted-wf",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-int-1",
                    workflowName: "interrupted-wf",
                    summary: "Working",
                    status: "running"
                )
            )
        ))
        // Trigger interrupt freeze, then run fallback cleanup deterministically
        var frozen = store.reducerBySessionKey[key] ?? StreamTurnReducer()
        frozen.freezeForInterrupt(at: 1_760_000_000_000)
        store.reducerBySessionKey[key] = frozen
        await SocketEventProjector(store: store).runInterruptFallbackCleanup(for: key, scope: store.taskScope)

        #expect(scene.activeWorkflowRuns.isEmpty)
        let landed = try #require(scene.activeMessages.last(where: { $0.id == "reply-run-int" }))
        #expect(landed.workflowRuns?.count == 1)
        #expect(landed.workflowRuns?.first?.status == "stopped")
    }

    @Test("Frozen workflow-only turn survives even when legacy fallback already reset the reducer")
    func frozenWorkflowSurvivesLegacyFallbackReset() async throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-race"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-race-1",
                runId: "run-race",
                taskType: "local_workflow",
                workflowName: "race-wf",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-race-1",
                    workflowName: "race-wf",
                    summary: "Working",
                    status: "running"
                )
            )
        ))
        // status:interrupted freezes reducer and captures frozen workflow snapshot
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "status", statusText: "interrupted", runId: "run-race")
        ))
        // Simulate legacy AppStore fallback resetting the reducer on a workflow-only turn
        var resetReducer = store.reducerBySessionKey[key] ?? StreamTurnReducer()
        resetReducer.reset()
        store.reducerBySessionKey[key] = resetReducer

        // Delayed agent_reply from an older run + repeated status:interrupted while only frozen backup remains
        // must NOT steal or clear the backup
        store.startedRunIdsBySessionKey[key, default: []].append("run-earlier-stale")
        store.handleSocketEvent(.agentReply(chatJid: key, text: "Older reply", runId: "run-earlier-stale"))
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "status", statusText: "interrupted", runId: "run-race")))
        #expect(scene.activeMessages.first(where: { $0.id == "reply-run-earlier-stale" })?.workflowRuns == nil)
        #expect(store.sharedData.frozenInterruptWorkflowRunsBySessionKey[key]?.runs.map(\.taskId) == ["wf-race-1"])

        await SocketEventProjector(store: store).runInterruptFallbackCleanup(for: key, scope: store.taskScope)

        let landed = try #require(scene.activeMessages.last(where: { $0.id == "reply-run-race" }))
        #expect(landed.workflowRuns?.count == 1)
        #expect(landed.workflowRuns?.first?.taskId == "wf-race-1")
        #expect(landed.workflowRuns?.first?.status == "stopped")
    }

    @Test("Authoritative failed new_message with sparse agents settles retained live running agents as failed")
    func authoritativeFailedMessageSettlesRetainedAgentsAsFailed() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-auth-fail"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-auth-fail",
                runId: "run-auth-fail",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-auth-fail",
                    workflowName: "audit",
                    summary: "Running",
                    status: "running",
                    agents: [WorkflowAgentSnapshot(index: 0, label: "w1", agentId: "ag-1", state: "running")]
                )
            )
        ))

        let failedServerMsg = ChatMessage(
            id: "msg-auth-fail",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "Workflow failed.",
            timestamp: "2026-12-28T00:08:00Z",
            isFromMe: true,
            deliveryRunId: "run-auth-fail",
            workflowRuns: [
                WorkflowRunSnapshot(
                    taskId: "wf-auth-fail",
                    workflowName: "audit",
                    summary: "Failed",
                    status: "failed",
                    agents: []
                ),
            ]
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: failedServerMsg))

        let landed = try #require(scene.activeMessages.last(where: { $0.id == "msg-auth-fail" }))
        #expect(landed.workflowRuns?.first?.status == "failed")
        #expect(landed.workflowRuns?.first?.agents.first?.state == "failed")
    }

    @Test("Unchanged heartbeat progress refreshes workflow activity slice without invalidating on text deltas, and promotion keeps stable disclosure ID")
    func heartbeatRefreshesActivityAndPromotionKeepsStableIdentity() throws {
        var reducer = StreamTurnReducer()
        reducer.start(startedAt: Date(timeIntervalSince1970: 1_760_000_000))
        reducer.apply(
            StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-hb-1",
                runId: "run-hb",
                taskType: "local_workflow",
                workflowName: "hb-wf",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-hb-1", workflowName: "hb-wf", summary: "Working", status: "running")
            ),
            nowMs: 1_760_000_000_000
        )
        let cell = LiveTurnCell(reducer: reducer)
        let initialActivity = try #require(cell.workflowLastActivityByTaskId["wf-hb-1"])

        // Text delta must NOT invalidate workflow activity
        var afterText = reducer
        afterText.apply(
            StreamEventPayload(eventType: "text_delta", text: "still talking", runId: "run-hb"),
            nowMs: 1_760_000_005_000
        )
        #expect(!invalidates({ _ = cell.workflowLastActivityByTaskId }, by: {
            cell.update(with: afterText)
        }))

        // Identical progress heartbeat DOES advance workflow activity
        var afterHeartbeat = afterText
        afterHeartbeat.apply(
            StreamEventPayload(
                eventType: "task_progress",
                taskId: "wf-hb-1",
                summary: "Working",
                runId: "run-hb"
            ),
            nowMs: 1_760_000_060_000
        )
        #expect(invalidates({ _ = cell.workflowLastActivityByTaskId }, by: {
            cell.update(with: afterHeartbeat)
        }))
        let updatedActivity = try #require(cell.workflowLastActivityByTaskId["wf-hb-1"])
        #expect(updatedActivity > initialActivity)

        // Disclosure ID & detail lookup stay stable across provisional toolUseId -> canonical taskId promotion
        let provisional = WorkflowRunSnapshot(taskId: "toolu_stable_1", summary: "Live", status: "running", toolUseId: "toolu_stable_1")
        let promoted = WorkflowRunSnapshot(taskId: "wf-canonical-1", summary: "Done", status: "completed", toolUseId: "toolu_stable_1")
        #expect(WorkflowSubagentRunsView.stableDisclosureID(for: provisional) == WorkflowSubagentRunsView.stableDisclosureID(for: promoted))
        #expect(WorkflowSubagentRunsView.matchingRun(for: provisional, in: [promoted])?.taskId == "wf-canonical-1")
    }

    @Test("run_finished synthetic reply followed by authoritative failed new_message settles unfinished agents as failed while preserving done agents")
    func syntheticFinishThenAuthoritativeFailedMessageFixesAgentStates() throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-syn-fail"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-sf-1",
                runId: "run-syn-fail",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-sf-1",
                    workflowName: "verify",
                    summary: "Running",
                    status: "running",
                    agents: [
                        WorkflowAgentSnapshot(index: 0, label: "a1", agentId: "ag-1", state: "done"),
                        WorkflowAgentSnapshot(index: 1, label: "a2", agentId: "ag-2", state: "running"),
                    ]
                )
            )
        ))
        // run_finished creates synthetic reply first
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run-syn-fail"))
        #expect(scene.activeMessages.last(where: { $0.id == "reply-run-syn-fail" }) != nil)

        // Authoritative failed server message arrives without agents
        let failedPersisted = ChatMessage(
            id: "msg-syn-fail",
            chatJid: key,
            sender: "assistant",
            senderName: "HappyClaw",
            content: "Workflow failed.",
            timestamp: "2026-12-28T00:09:00Z",
            isFromMe: true,
            deliveryRunId: "run-syn-fail",
            workflowRuns: [
                WorkflowRunSnapshot(taskId: "wf-sf-1", workflowName: "verify", summary: "Failed", status: "failed", agents: []),
            ]
        )
        store.handleSocketEvent(.newMessage(chatJid: key, message: failedPersisted))

        let finalMsg = try #require(scene.activeMessages.last(where: { $0.id == "msg-syn-fail" }))
        let agents = try #require(finalMsg.workflowRuns?.first?.agents)
        #expect(finalMsg.workflowRuns?.first?.status == "failed")
        #expect(agents.first(where: { $0.agentId == "ag-1" })?.state == "done")
        #expect(agents.first(where: { $0.agentId == "ag-2" })?.state == "failed")
    }

    @Test("Interrupt fallback generation fence prevents run A cleanup from mutating run B, and queued run B preserves run A's frozen workflows")
    func interruptFallbackGenerationAndQueuedTransitionRetention() async throws {
        let (store, scene, defaults, suite) = try makeScene()
        defer { defaults.removePersistentDomain(forName: suite) }

        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-A"))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-A",
                runId: "run-A",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-A", workflowName: "wf-A", summary: "Running", status: "running")
            )
        ))
        store.handleSocketEvent(.streamEvent(
            chatJid: key,
            payload: StreamEventPayload(eventType: "status", statusText: "interrupted", runId: "run-A")
        ))
        let staleGen = store.sharedData.interruptFallbackGenerationBySessionKey[key] ?? 0

        // Queued run B starts before run A's interrupt_partial lands -> run A's frozen workflow is preserved
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run-B"))
        store.stoppingSessionKeys.insert(key)
        let preservedA = try #require(scene.activeMessages.last(where: { $0.id == "reply-run-A" }))
        #expect(preservedA.workflowRuns?.first?.taskId == "wf-A")
        #expect(preservedA.workflowRuns?.first?.status == "stopped")

        // Stale delayed cleanup from run A must NOT clear run B's stopping flag
        await SocketEventProjector(store: store).runInterruptFallbackCleanup(
            for: key,
            scope: store.taskScope,
            expectedGeneration: staleGen
        )
        #expect(store.stoppingSessionKeys.contains(key))
    }
}
