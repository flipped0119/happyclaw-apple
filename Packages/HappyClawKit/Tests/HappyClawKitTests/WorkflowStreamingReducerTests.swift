import Foundation
import Testing
@testable import HappyClawKit

@Suite("Workflow Live Streaming · Reducer Lifecycle & Reconnect")
struct WorkflowStreamingReducerTests {
    // MARK: - StreamTurnReducer Full Lifecycle

    @Test("StreamTurnReducer merges task_start -> task_progress (sparse-safe) -> task_updated -> task_notification")
    func fullWorkflowLifecyclePreservesRichStateAcrossSparseFrames() {
        var reducer = StreamTurnReducer()
        reducer.start(startedAt: Date(timeIntervalSince1970: 1))

        // 1. task_start with taskType == local_workflow before any workflowRun projection arrives
        reducer.apply(
            StreamEventPayload(
                eventType: "task_start",
                toolUseId: "tu-wf-1",
                taskId: "wf-1",
                taskDescription: "Review changed files",
                taskType: "local_workflow",
                workflowName: "review-changes"
            ),
            nowMs: 1_000
        )
        #expect(reducer.workflowRuns.count == 1)
        #expect(reducer.workflowRuns[0].taskId == "wf-1")
        #expect(reducer.workflowRuns[0].workflowName == "review-changes")
        #expect(reducer.workflowRuns[0].status == "running")
        #expect(reducer.workflowRuns[0].startTime == 1_000)
        #expect(reducer.hasActiveWorkflowRuns == true)
        #expect(reducer.workflowRunTaskIds == ["wf-1"])

        // 2. task_progress #1 delivers full phases, agents, runId, and earlier authoritative startTime
        let richRun = WorkflowRunSnapshot(
            taskId: "wf-1",
            runId: "wf-run-42",
            workflowName: "review-changes",
            summary: "Phase 1: Review",
            status: "running",
            startTime: 950,
            agentCount: 2,
            phases: [
                WorkflowPhaseSnapshot(index: 0, title: "Review", detail: "2 dimensions"),
                WorkflowPhaseSnapshot(index: 1, title: "Verify", detail: "adversarial")
            ],
            agents: [
                WorkflowAgentSnapshot(index: 0, label: "review:bugs", phaseIndex: 0, state: "done", tokens: 1200, toolCalls: 3),
                WorkflowAgentSnapshot(index: 1, label: "review:perf", phaseIndex: 0, state: "running", lastToolName: "Grep")
            ]
        )
        reducer.apply(
            StreamEventPayload(
                eventType: "task_progress",
                taskId: "wf-1",
                summary: "Phase 1: Review",
                workflowRun: richRun,
                lastToolName: "Grep",
                sdkTaskUsage: SDKTaskUsage(totalTokens: 2_500, toolUses: 5, durationMs: 1_400)
            ),
            nowMs: 2_400
        )
        #expect(reducer.workflowRuns.count == 1)
        #expect(reducer.workflowRuns[0].runId == "wf-run-42")
        #expect(reducer.workflowRuns[0].startTime == 950)
        #expect(reducer.workflowRuns[0].phases.count == 2)
        #expect(reducer.workflowRuns[0].agents.count == 2)
        #expect(reducer.workflowRuns[0].totalTokens == 2_500)
        #expect(reducer.workflowRuns[0].totalToolCalls == 5)
        #expect(reducer.workflowRuns[0].durationMs == 1_400)

        // 3. task_progress #2 is a sparse frame (empty phases/agents, nil runId/workflowName/startTime)
        //    Existing phases, agents, runId, workflowName, and startTime MUST survive.
        let sparseRun = WorkflowRunSnapshot(
            taskId: "wf-1",
            runId: nil,
            workflowName: nil,
            summary: "Phase 2: Verify",
            status: "running",
            phases: [],
            agents: []
        )
        reducer.apply(
            StreamEventPayload(
                eventType: "task_progress",
                taskId: "wf-1",
                summary: "Phase 2: Verify",
                workflowRun: sparseRun,
                sdkTaskUsage: SDKTaskUsage(totalTokens: 6_100, toolUses: 11, durationMs: 4_200)
            ),
            nowMs: 5_200
        )
        #expect(reducer.workflowRuns.count == 1)
        #expect(reducer.workflowRuns[0].runId == "wf-run-42")
        #expect(reducer.workflowRuns[0].workflowName == "review-changes")
        #expect(reducer.workflowRuns[0].startTime == 950)
        #expect(reducer.workflowRuns[0].summary == "Phase 2: Verify")
        #expect(reducer.workflowRuns[0].phases.count == 2)
        #expect(reducer.workflowRuns[0].agents.count == 2)
        #expect(reducer.workflowRuns[0].totalTokens == 6_100)
        #expect(reducer.workflowRuns[0].totalToolCalls == 11)
        #expect(reducer.workflowRuns[0].durationMs == 4_200)

        // 4. task_notification completes the workflow without resending phases/agents
        reducer.apply(
            StreamEventPayload(
                eventType: "task_notification",
                taskId: "wf-1",
                taskStatus: "completed",
                summary: "Verified 1 confirmed finding",
                sdkTaskUsage: SDKTaskUsage(totalTokens: 8_000, toolUses: 15, durationMs: 6_000)
            ),
            nowMs: 7_000
        )
        #expect(reducer.workflowRuns.count == 1)
        #expect(reducer.workflowRuns[0].status == "completed")
        #expect(reducer.workflowRuns[0].completedAt == 7_000)
        #expect(reducer.workflowRuns[0].summary == "Verified 1 confirmed finding")
        #expect(reducer.workflowRuns[0].phases.count == 2)
        #expect(reducer.workflowRuns[0].agents.count == 2)
        #expect(reducer.workflowRuns[0].agents[0].state == "done")
        #expect(reducer.workflowRuns[0].agents[1].state == "done")
        #expect(reducer.workflowRuns[0].agents[1].completedAt == 7_000)
        #expect(reducer.workflowRuns[0].totalTokens == 8_000)
        #expect(reducer.workflowRuns[0].totalToolCalls == 15)
        #expect(reducer.workflowRuns[0].durationMs == 6_000)
        #expect(reducer.hasActiveWorkflowRuns == false)
    }

    @Test("StreamTurnReducer handles task_started alias, task_updated patch error, failed and killed notifications")
    func taskUpdatedPatchAndTerminalStatuses() {
        var reducer = StreamTurnReducer()

        // task_started alias + failed via task_updated patch
        reducer.apply(
            StreamEventPayload(
                eventType: "task_started",
                taskId: "wf-fail",
                taskDescription: "Run migration",
                taskType: "local_workflow",
                workflowName: "migrate"
            ),
            nowMs: 1_000
        )
        reducer.apply(
            StreamEventPayload(
                eventType: "task_updated",
                taskId: "wf-fail",
                taskPatch: StreamTaskPatch(
                    status: "failed",
                    description: "Migration aborted",
                    endTime: 2_500,
                    error: "Exit code 2"
                )
            ),
            nowMs: 2_600
        )
        #expect(reducer.workflowRuns.count == 1)
        #expect(reducer.workflowRuns[0].status == "failed")
        #expect(reducer.workflowRuns[0].completedAt == 2_500)
        #expect(reducer.workflowRuns[0].error == "Exit code 2")
        #expect(reducer.workflowRuns[0].summary == "Migration aborted")
        #expect(reducer.steps.first(where: { $0.taskId == "wf-fail" })?.status == .error)
        #expect(reducer.steps.first(where: { $0.taskId == "wf-fail" })?.endedAt == 2_500)

        // Second workflow killed via task_notification -> maps to "stopped" (matching src/web.ts)
        reducer.apply(
            StreamEventPayload(
                eventType: "task_progress",
                taskId: "wf-kill",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-kill",
                    workflowName: "audit",
                    summary: "Auditing",
                    status: "running",
                    phases: [WorkflowPhaseSnapshot(index: 0, title: "Scan")]
                )
            ),
            nowMs: 3_000
        )
        reducer.apply(
            StreamEventPayload(
                eventType: "task_notification",
                taskId: "wf-kill",
                taskStatus: "killed",
                summary: "Cancelled by user"
            ),
            nowMs: 3_500
        )

        #expect(reducer.workflowRuns.count == 2)
        // Insertion order preserved
        #expect(reducer.workflowRuns[0].taskId == "wf-fail")
        #expect(reducer.workflowRuns[1].taskId == "wf-kill")
        #expect(reducer.workflowRuns[1].status == "stopped")
        #expect(reducer.workflowRuns[1].completedAt == 3_500)
        #expect(reducer.workflowRuns[1].phases.count == 1)
    }

    @Test("applySnapshot restores workflows from taskStates idempotently, ignores plain subagents, and fences stale snapshots")
    func snapshotRecoveryIdempotencyAndStalenessFencing() {
        var reducer = StreamTurnReducer()

        let snapshot = StreamSnapshotPayload(
            partialText: "",
            thinkingText: "",
            taskStates: [
                StreamSnapshotTaskState(
                    id: "subagent-plain",
                    title: "Explore files",
                    status: "running",
                    taskType: "subagent"
                ),
                StreamSnapshotTaskState(
                    id: "wf-1",
                    title: "Review PR",
                    status: "running",
                    taskType: "local_workflow",
                    workflowName: "review-pr",
                    workflowRun: WorkflowRunSnapshot(
                        taskId: "wf-1",
                        runId: "run-snap-1",
                        workflowName: "review-pr",
                        summary: "Reviewing",
                        status: "running",
                        startTime: 1_000,
                        phases: [WorkflowPhaseSnapshot(index: 0, title: "Review")],
                        agents: [WorkflowAgentSnapshot(index: 0, label: "review:bugs", state: "running")]
                    ),
                    usage: SDKTaskUsage(totalTokens: 3_000, toolUses: 4, durationMs: 1_200),
                    updatedAt: 2_200
                ),
                StreamSnapshotTaskState(
                    id: "wf-synth",
                    title: "Synthesized workflow",
                    status: "running",
                    taskType: "local_workflow",
                    workflowName: "synth-wf",
                    usage: SDKTaskUsage(totalTokens: 500, toolUses: 1, durationMs: 400),
                    latestSummary: "Starting up",
                    updatedAt: 2_500
                )
            ]
        )

        // First reconnect hydration
        reducer.applySnapshot(snapshot, nowMs: 3_000)
        #expect(reducer.workflowRuns.count == 2)
        #expect(reducer.workflowRuns[0].taskId == "wf-1")
        #expect(reducer.workflowRuns[0].phases.count == 1)
        #expect(reducer.workflowRuns[0].totalTokens == 3_000)
        #expect(reducer.workflowRuns[1].taskId == "wf-synth")
        #expect(reducer.workflowRuns[1].workflowName == "synth-wf")
        #expect(reducer.workflowRuns[1].summary == "Starting up")
        #expect(reducer.workflowRuns[1].totalTokens == 500)

        // Repeated applySnapshot is idempotent (no duplicate entries)
        reducer.applySnapshot(snapshot, nowMs: 3_100)
        #expect(reducer.workflowRuns.count == 2)

        // Live event completes wf-1 at t=5000ms
        reducer.apply(
            StreamEventPayload(
                eventType: "task_notification",
                taskId: "wf-1",
                taskStatus: "completed",
                summary: "All done",
                sdkTaskUsage: SDKTaskUsage(totalTokens: 9_000, toolUses: 12, durationMs: 4_000)
            ),
            nowMs: 5_000
        )
        #expect(reducer.workflowRuns[0].status == "completed")
        #expect(reducer.workflowRuns[0].totalTokens == 9_000)

        // Stale snapshot (requestedAt=4s < lastLiveWriteAt=5s) must NOT revert wf-1 back to running
        reducer.applySnapshot(
            snapshot,
            requestedAt: Date(timeIntervalSince1970: 4),
            nowMs: 5_500
        )
        #expect(reducer.workflowRuns[0].status == "completed")
        #expect(reducer.workflowRuns[0].totalTokens == 9_000)
        #expect(reducer.workflowRuns[0].phases.count == 1)

        // Sparse snapshot with nil/empty taskStates must NOT wipe recovered workflowRuns
        reducer.applySnapshot(StreamSnapshotPayload(taskStates: nil), nowMs: 6_000)
        #expect(reducer.workflowRuns.count == 2)
    }

    @Test("freezeForInterrupt, finish, and reset settle and clear workflowRuns cleanly")
    func interruptFinishAndResetSemantics() {
        var reducer = StreamTurnReducer()
        reducer.apply(
            StreamEventPayload(
                eventType: "task_progress",
                taskId: "wf-active",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-active",
                    workflowName: "audit",
                    summary: "Running agents",
                    status: "running",
                    phases: [WorkflowPhaseSnapshot(index: 0, title: "Audit")],
                    agents: [
                        WorkflowAgentSnapshot(index: 0, label: "a1", state: "done", completedAt: 1_500),
                        WorkflowAgentSnapshot(index: 1, label: "a2", state: "running"),
                        WorkflowAgentSnapshot(index: 2, label: "a3", state: "queued")
                    ]
                )
            ),
            nowMs: 2_000
        )

        // Interrupt freezes running workflow and running/queued agents to stopped
        reducer.freezeForInterrupt(at: 2_500)
        #expect(reducer.isInterrupted == true)
        #expect(reducer.shouldDisplayLiveTurn == true)
        #expect(reducer.workflowRuns[0].status == "stopped")
        #expect(reducer.workflowRuns[0].completedAt == 2_500)
        #expect(reducer.workflowRuns[0].agents[0].state == "done")
        #expect(reducer.workflowRuns[0].agents[0].completedAt == 1_500)
        #expect(reducer.workflowRuns[0].agents[1].state == "stopped")
        #expect(reducer.workflowRuns[0].agents[1].completedAt == 2_500)
        #expect(reducer.workflowRuns[0].agents[2].state == "stopped")
        #expect(reducer.workflowRuns[0].agents[2].completedAt == 2_500)

        // Late workflow delta after interrupt is ignored
        reducer.apply(
            StreamEventPayload(
                eventType: "task_progress",
                taskId: "wf-active",
                summary: "Late update",
                sdkTaskUsage: SDKTaskUsage(totalTokens: 99_999, toolUses: 99, durationMs: 99_999)
            ),
            nowMs: 3_000
        )
        #expect(reducer.workflowRuns[0].status == "stopped")
        #expect(reducer.workflowRuns[0].totalTokens == nil)

        // Reset clears workflowRuns completely
        reducer.reset()
        #expect(reducer.workflowRuns.isEmpty)
        #expect(reducer.workflowRunTaskIds.isEmpty)
        #expect(reducer.hasActiveWorkflowRuns == false)

        // finish(at:) settles residual running workflow to completed without touching failed runs
        reducer.apply(
            StreamEventPayload(
                eventType: "task_progress",
                taskId: "wf-run",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-run",
                    summary: "Still running",
                    status: "running",
                    agents: [WorkflowAgentSnapshot(index: 0, label: "w1", state: "running")]
                )
            ),
            nowMs: 4_000
        )
        reducer.apply(
            StreamEventPayload(
                eventType: "task_notification",
                taskId: "wf-err",
                taskStatus: "failed",
                summary: "Already failed",
                taskType: "local_workflow"
            ),
            nowMs: 4_100
        )
        reducer.finish(at: 5_000)
        #expect(reducer.workflowRuns[0].status == "completed")
        #expect(reducer.workflowRuns[0].completedAt == 5_000)
        #expect(reducer.workflowRuns[0].agents[0].state == "done")
        #expect(reducer.workflowRuns[1].status == "failed")
        #expect(reducer.workflowRuns[1].completedAt == 4_100)
    }

    @Test("Reconnect reconciles terminal outer taskState status, outer latestSummary/usage, per-workflow fencing, and pre-snapshot notifications")
    func reconnectEdgeCasesAndFinalMetricPrecedence() {
        // 1. Server updateSnapshotTask can leave nested workflowRun.status == "running" when outer taskState.status == "error"
        //    and puts sparse notification summary/usage on outer taskState.latestSummary / taskState.usage.
        var reducer = StreamTurnReducer()
        let terminalOuterSnapshot = StreamSnapshotPayload(
            taskStates: [
                StreamSnapshotTaskState(
                    id: "wf-outer-err",
                    title: "Outer failed",
                    status: "error",
                    taskType: "local_workflow",
                    workflowName: "audit-pr",
                    workflowRun: WorkflowRunSnapshot(
                        taskId: "wf-outer-err",
                        workflowName: "audit-pr",
                        summary: "Earlier progress summary",
                        status: "running",
                        durationMs: 1_200,
                        totalTokens: 2_500,
                        totalToolCalls: 4,
                        phases: [WorkflowPhaseSnapshot(index: 0, title: "Scan")],
                        agents: [
                            WorkflowAgentSnapshot(index: 0, label: "a1", state: "done", completedAt: 1_100),
                            WorkflowAgentSnapshot(index: 1, label: "a2", state: "running")
                        ]
                    ),
                    usage: SDKTaskUsage(totalTokens: 8_000, toolUses: 12, durationMs: 4_500),
                    latestSummary: "Runner exited with code 1",
                    updatedAt: 5_000
                )
            ]
        )
        reducer.applySnapshot(terminalOuterSnapshot, nowMs: 5_100)
        #expect(reducer.workflowRuns.count == 1)
        #expect(reducer.workflowRuns[0].status == "failed")
        #expect(reducer.workflowRuns[0].summary == "Runner exited with code 1")
        #expect(reducer.workflowRuns[0].totalTokens == 8_000)
        #expect(reducer.workflowRuns[0].totalToolCalls == 12)
        #expect(reducer.workflowRuns[0].durationMs == 4_500)
        #expect(reducer.workflowRuns[0].completedAt == 5_000)
        #expect(reducer.workflowRuns[0].agents[0].state == "done")
        #expect(reducer.workflowRuns[0].agents[1].state == "failed")
        // finish() must NOT convert a failed workflow to completed
        reducer.finish(at: 6_000)
        #expect(reducer.workflowRuns[0].status == "failed")

        // 2. Per-workflow live-write fencing: an unrelated text_delta after requestedAt must NOT
        //    prevent workflow A from recovering its completed status from stream_snapshot.
        var fenced = StreamTurnReducer()
        fenced.apply(
            StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-a",
                taskDescription: "Workflow A",
                taskType: "local_workflow",
                workflowName: "wf-a"
            ),
            nowMs: 1_000
        )
        // Reconnect requests snapshot at t=4s; unrelated text_delta lands live at t=5s
        fenced.apply(StreamEventPayload(eventType: "text_delta", text: "Continuing..."), nowMs: 5_000)
        let completedASnapshot = StreamSnapshotPayload(
            taskStates: [
                StreamSnapshotTaskState(
                    id: "wf-a",
                    title: "Workflow A",
                    status: "completed",
                    taskType: "local_workflow",
                    workflowName: "wf-a",
                    workflowRun: WorkflowRunSnapshot(
                        taskId: "wf-a",
                        workflowName: "wf-a",
                        summary: "Completed offline",
                        status: "completed",
                        completedAt: 3_500,
                        totalTokens: 4_200
                    )
                )
            ]
        )
        fenced.applySnapshot(
            completedASnapshot,
            requestedAt: Date(timeIntervalSince1970: 4),
            nowMs: 5_200
        )
        #expect(fenced.workflowRuns[0].status == "completed")
        #expect(fenced.workflowRuns[0].summary == "Completed offline")
        #expect(fenced.workflowRuns[0].totalTokens == 4_200)

        // 3. Cold reconnect: sparse task_notification arrives BEFORE stream_snapshot reveals task is a workflow.
        var cold = StreamTurnReducer()
        cold.apply(
            StreamEventPayload(
                eventType: "task_notification",
                taskId: "wf-cold",
                taskStatus: "completed",
                summary: "Finished before snapshot arrived",
                sdkTaskUsage: SDKTaskUsage(totalTokens: 7_700, toolUses: 9, durationMs: 3_300)
            ),
            nowMs: 8_000
        )
        #expect(cold.workflowRuns.isEmpty)
        let olderColdSnapshot = StreamSnapshotPayload(
            taskStates: [
                StreamSnapshotTaskState(
                    id: "wf-cold",
                    title: "Cold Workflow",
                    status: "running",
                    taskType: "local_workflow",
                    workflowName: "cold-wf",
                    workflowRun: WorkflowRunSnapshot(
                        taskId: "wf-cold",
                        workflowName: "cold-wf",
                        summary: "Still running in older snapshot",
                        status: "running",
                        phases: [WorkflowPhaseSnapshot(index: 0, title: "Run")],
                        agents: [WorkflowAgentSnapshot(index: 0, label: "w1", state: "running")]
                    )
                )
            ]
        )
        cold.applySnapshot(
            olderColdSnapshot,
            requestedAt: Date(timeIntervalSince1970: 7),
            nowMs: 8_100
        )
        #expect(cold.workflowRuns.count == 1)
        #expect(cold.workflowRuns[0].status == "completed")
        #expect(cold.workflowRuns[0].summary == "Finished before snapshot arrived")
        #expect(cold.workflowRuns[0].totalTokens == 7_700)
        #expect(cold.workflowRuns[0].phases.count == 1)
        #expect(cold.workflowRuns[0].agents[0].state == "done")

        // 4. Explicit final workflowRun metrics on task_notification take precedence over differing sdkTaskUsage.
        var finalMetrics = StreamTurnReducer()
        finalMetrics.apply(
            StreamEventPayload(
                eventType: "task_notification",
                taskId: "wf-final",
                taskStatus: "completed",
                summary: "Done",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-final",
                    workflowName: "final-wf",
                    summary: "Output-file totals",
                    status: "completed",
                    durationMs: 5_900,
                    totalTokens: 7_800,
                    totalToolCalls: 14
                ),
                sdkTaskUsage: SDKTaskUsage(totalTokens: 7_500, toolUses: 12, durationMs: 6_100)
            ),
            nowMs: 9_000
        )
        #expect(finalMetrics.workflowRuns[0].totalTokens == 7_800)
        #expect(finalMetrics.workflowRuns[0].totalToolCalls == 14)
        #expect(finalMetrics.workflowRuns[0].durationMs == 5_900)

        // 5. Snapshot hydration of that same authoritative final workflowRun preserves durationMs=5900 over usage.durationMs=6100.
        var snapFinal = StreamTurnReducer()
        snapFinal.applySnapshot(
            StreamSnapshotPayload(
                taskStates: [
                    StreamSnapshotTaskState(
                        id: "wf-final",
                        title: "Final",
                        status: "completed",
                        taskType: "local_workflow",
                        workflowName: "final-wf",
                        workflowRun: WorkflowRunSnapshot(
                            taskId: "wf-final",
                            workflowName: "final-wf",
                            summary: "Output-file totals",
                            status: "completed",
                            durationMs: 5_900,
                            totalTokens: 7_800,
                            totalToolCalls: 14
                        ),
                        usage: SDKTaskUsage(totalTokens: 7_500, toolUses: 12, durationMs: 6_100)
                    )
                ]
            ),
            nowMs: 9_100
        )
        #expect(snapFinal.workflowRuns[0].totalTokens == 7_800)
        #expect(snapFinal.workflowRuns[0].totalToolCalls == 14)
        #expect(snapFinal.workflowRuns[0].durationMs == 5_900)

        // 6. Buffered older sparse task_progress before a newer identifying task_notification must NOT revert status back to running.
        var orderedBuffer = StreamTurnReducer()
        orderedBuffer.apply(
            StreamEventPayload(
                eventType: "task_progress",
                taskId: "wf-order",
                summary: "Earlier progress",
                sdkTaskUsage: SDKTaskUsage(totalTokens: 1_500, toolUses: 2, durationMs: 900)
            ),
            nowMs: 2_000
        )
        orderedBuffer.apply(
            StreamEventPayload(
                eventType: "task_notification",
                taskId: "wf-order",
                taskStatus: "completed",
                summary: "Completed",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-order",
                    workflowName: "order-wf",
                    summary: "Completed",
                    status: "completed",
                    agents: [WorkflowAgentSnapshot(index: 0, label: "a1", state: "running")]
                )
            ),
            nowMs: 5_000
        )
        #expect(orderedBuffer.workflowRuns.count == 1)
        #expect(orderedBuffer.workflowRuns[0].status == "completed")
        #expect(orderedBuffer.workflowRuns[0].summary == "Completed")
        #expect(orderedBuffer.workflowRuns[0].totalTokens == 1_500)
        #expect(orderedBuffer.workflowRuns[0].agents[0].state == "done")

        // 7. Provisional toolUseId key promotes to canonical taskId when rich workflowRun arrives,
        //    and terminal snapshot with empty agents settles retained running agents.
        var promoted = StreamTurnReducer()
        promoted.apply(
            StreamEventPayload(
                eventType: "task_start",
                toolUseId: "tu-only-1",
                taskDescription: "Starting workflow",
                taskType: "local_workflow",
                workflowName: "promo-wf"
            ),
            nowMs: 1_000
        )
        #expect(promoted.workflowRuns[0].taskId == "tu-only-1")
        promoted.apply(
            StreamEventPayload(
                eventType: "task_progress",
                toolUseId: "tu-only-1",
                taskId: "wf-canonical-1",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-canonical-1",
                    workflowName: "promo-wf",
                    summary: "Working",
                    status: "running",
                    toolUseId: "tu-only-1",
                    agents: [WorkflowAgentSnapshot(index: 0, label: "worker", state: "running")]
                )
            ),
            nowMs: 2_000
        )
        #expect(promoted.workflowRuns.count == 1)
        #expect(promoted.workflowRuns[0].taskId == "wf-canonical-1")
        promoted.applySnapshot(
            StreamSnapshotPayload(
                taskStates: [
                    StreamSnapshotTaskState(
                        id: "wf-canonical-1",
                        title: "Promo",
                        status: "completed",
                        taskType: "local_workflow",
                        workflowName: "promo-wf",
                        workflowRun: WorkflowRunSnapshot(
                            taskId: "wf-canonical-1",
                            summary: "Finished remotely",
                            status: "completed",
                            completedAt: 3_000,
                            phases: [],
                            agents: []
                        )
                    )
                ]
            ),
            nowMs: 3_100
        )
        #expect(promoted.workflowRuns.count == 1)
        #expect(promoted.workflowRuns[0].status == "completed")
        #expect(promoted.workflowRuns[0].agents[0].state == "done")
    }
}
