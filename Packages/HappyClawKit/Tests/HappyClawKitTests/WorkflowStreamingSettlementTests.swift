import Foundation
import Testing
@testable import HappyClawKit

@Suite("Workflow Live Streaming · Settlement & Sparse Merge Guards")
struct WorkflowStreamingSettlementTests {
    @Test("Late sparse task_progress and running snapshots never reopen a terminal workflow")
    func lateProgressNeverReopensTerminalWorkflow() {
        var reducer = StreamTurnReducer()
        reducer.start(startedAt: Date(timeIntervalSince1970: 1))
        reducer.apply(
            StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-term-1",
                taskType: "local_workflow",
                workflowName: "guard-test",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-term-1",
                    runId: "run-same",
                    workflowName: "guard-test",
                    summary: "Running",
                    status: "running",
                    startTime: 1_760_000_000_000
                )
            ),
            nowMs: 1_760_000_000_000
        )
        reducer.apply(
            StreamEventPayload(
                eventType: "task_notification",
                taskId: "wf-term-1",
                taskStatus: "failed",
                summary: "Boom"
            ),
            nowMs: 1_760_000_005_000
        )
        #expect(reducer.workflowRuns.first?.status == "failed")

        // Late sparse task_progress with no status or running snapshot must keep failed
        reducer.apply(
            StreamEventPayload(
                eventType: "task_progress",
                taskId: "wf-term-1",
                summary: "Late telemetry"
            ),
            nowMs: 1_760_000_006_000
        )
        #expect(reducer.workflowRuns.first?.status == "failed")

        reducer.apply(
            StreamEventPayload(
                eventType: "task_progress",
                taskId: "wf-term-1",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-term-1",
                    runId: "run-same",
                    summary: "Stale running frame",
                    status: "running"
                )
            ),
            nowMs: 1_760_000_007_000
        )
        #expect(reducer.workflowRuns.first?.status == "failed")

        reducer.finish(at: 1_760_000_008_000)
        #expect(reducer.workflowRuns.first?.status == "failed")
    }

    @Test("Sparse non-empty agent updates preserve sibling agents and omitted agent metadata")
    func sparseAgentUpdatePreservesSiblingsAndMetadata() {
        var reducer = StreamTurnReducer()
        reducer.start(startedAt: Date(timeIntervalSince1970: 1))
        reducer.apply(
            StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-sparse-ag",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-sparse-ag",
                    workflowName: "audit",
                    summary: "Two agents",
                    status: "running",
                    agents: [
                        WorkflowAgentSnapshot(
                            index: 0, label: "bugs", agentId: "ag-0",
                            model: "opus", fallbackModel: "sonnet", state: "running",
                            attempt: 2, promptPreview: "Audit bugs"
                        ),
                        WorkflowAgentSnapshot(
                            index: 1, label: "perf", agentId: "ag-1",
                            model: "sonnet", state: "running", promptPreview: "Audit perf"
                        ),
                    ]
                )
            ),
            nowMs: 1_000
        )

        // Sparse update mentioning ONLY ag-0 without fallbackModel/attempt/promptPreview
        reducer.apply(
            StreamEventPayload(
                eventType: "task_progress",
                taskId: "wf-sparse-ag",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-sparse-ag",
                    summary: "Agent 0 finished",
                    status: "running",
                    agents: [
                        WorkflowAgentSnapshot(
                            index: 0, label: "bugs", agentId: "ag-0",
                            state: "done", resultPreview: "0 bugs"
                        ),
                    ]
                )
            ),
            nowMs: 2_000
        )

        let agents = reducer.workflowRuns.first?.agents ?? []
        #expect(agents.count == 2)
        #expect(agents[0].state == "done")
        #expect(agents[0].fallbackModel == "sonnet")
        #expect(agents[0].attempt == 2)
        #expect(agents[0].promptPreview == "Audit bugs")
        #expect(agents[0].resultPreview == "0 bugs")
        #expect(agents[1].agentId == "ag-1")
        #expect(agents[1].promptPreview == "Audit perf")
    }

    @Test("Active status aliases settle on finish/interrupt/fail and fail preserves completed workflows")
    func activeAliasSettlementAndFailurePreservesCompleted() {
        var reducer = StreamTurnReducer()
        reducer.start(startedAt: Date(timeIntervalSince1970: 1))
        reducer.workflowRuns = [
            WorkflowRunSnapshot(
                taskId: "wf-done",
                summary: "Already done",
                status: "completed",
                agents: [WorkflowAgentSnapshot(index: 0, label: "a", state: "done")]
            ),
            WorkflowRunSnapshot(
                taskId: "wf-alias",
                summary: "In progress",
                status: "in_progress",
                agents: [WorkflowAgentSnapshot(index: 0, label: "b", state: "pending")]
            ),
        ]
        #expect(reducer.hasActiveWorkflowRuns == true)

        var failedReducer = reducer
        failedReducer.fail(at: 5_000)
        #expect(failedReducer.workflowRuns[0].status == "completed")
        #expect(failedReducer.workflowRuns[0].agents[0].state == "done")
        #expect(failedReducer.workflowRuns[1].status == "failed")
        #expect(failedReducer.workflowRuns[1].agents[0].state == "failed")

        var stoppedReducer = reducer
        stoppedReducer.freezeForInterrupt(at: 5_000)
        #expect(stoppedReducer.workflowRuns[0].status == "completed")
        #expect(stoppedReducer.workflowRuns[1].status == "stopped")
        #expect(stoppedReducer.workflowRuns[1].agents[0].state == "stopped")

        var finishedReducer = reducer
        finishedReducer.finish(at: 5_000)
        #expect(finishedReducer.workflowRuns[1].status == "completed")
        #expect(finishedReducer.workflowRuns[1].agents[0].state == "done")
    }

    @Test("Tool-only workflow task_start assigns provisional toolUseId to generic task step")
    func toolOnlyTaskStartStepIdMatchesProvisionalWorkflow() {
        var reducer = StreamTurnReducer()
        reducer.apply(
            StreamEventPayload(
                eventType: "task_start",
                toolUseId: "tu-provisional-9",
                taskType: "local_workflow",
                workflowName: "tool-only"
            ),
            nowMs: 1_000
        )
        let step = reducer.steps.first(where: { $0.kind == .task })
        #expect(step?.id == "tu-provisional-9")
        #expect(step?.taskId == "tu-provisional-9")
        #expect(step?.toolUseId == "tu-provisional-9")
        #expect(reducer.workflowRuns.first?.taskId == "tu-provisional-9")
    }

    @Test("Out-of-range thinkingStartedAt does not trap during finish, fail, or freezeForInterrupt")
    func outOfRangeThinkingTimestampDoesNotTrap() {
        var reducer = StreamTurnReducer()
        reducer.applySnapshot(
            StreamSnapshotPayload(
                partialText: "",
                thinkingText: "deep thought",
                isThinking: true,
                thinkingStartedAt: 1e20
            ),
            nowMs: 1_760_000_000_000
        )
        var rFinish = reducer
        rFinish.finish(at: 1_760_000_005_000)
        #expect(rFinish.steps.first?.durationMs == 0)

        var rFail = reducer
        rFail.fail(at: 1_760_000_005_000)
        #expect(rFail.steps.first?.durationMs == 0)

        var rFreeze = reducer
        rFreeze.freezeForInterrupt(at: 1_760_000_005_000)
        #expect(rFreeze.steps.first?.durationMs == 0)
    }

    @Test("Provisional ID promotion replays buffered notifications, terminal aliases settle done, and late progress preserves metrics")
    func promotionReplaysBufferedAndPreservesTerminalMetrics() {
        var reducer = StreamTurnReducer()
        // 1. Provisional tool-only workflow starts under U
        reducer.apply(
            StreamEventPayload(
                eventType: "task_start",
                toolUseId: "tu-link-1",
                taskType: "local_workflow",
                workflowName: "link-wf"
            ),
            nowMs: 1_000
        )
        // 2. Sparse failed notification arrives with canonical T only (buffered under T)
        reducer.apply(
            StreamEventPayload(
                eventType: "task_notification",
                taskId: "wf-canon-1",
                taskStatus: "failed",
                summary: "Task failed"
            ),
            nowMs: 2_000
        )
        // 3. Running workflow frame links T to U -> must replay buffered failure and stay failed
        reducer.apply(
            StreamEventPayload(
                eventType: "task_progress",
                toolUseId: "tu-link-1",
                taskId: "wf-canon-1",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-canon-1",
                    workflowName: "link-wf",
                    summary: "Running",
                    status: "running",
                    toolUseId: "tu-link-1"
                )
            ),
            nowMs: 1_500
        )
        #expect(reducer.workflowRuns.count == 1)
        #expect(reducer.workflowRuns[0].taskId == "wf-canon-1")
        #expect(reducer.workflowRuns[0].status == "failed")

        // Terminal alias "done" settles active agents to "done", not "failed"
        var aliasReducer = StreamTurnReducer()
        aliasReducer.apply(
            StreamEventPayload(
                eventType: "task_progress",
                taskId: "wf-done-alias",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "", // blank nested taskId must fall back to outer taskId
                    runId: "exec-1",
                    workflowName: "alias-wf",
                    summary: "Completed all",
                    status: "done",
                    durationMs: 9_000,
                    totalTokens: 8_000,
                    totalToolCalls: 12,
                    agents: [WorkflowAgentSnapshot(index: 0, label: "a1", state: "running")]
                )
            ),
            nowMs: 3_000
        )
        #expect(aliasReducer.workflowRuns[0].taskId == "wf-done-alias")
        #expect(aliasReducer.workflowRuns[0].agents[0].state == "done")

        // Late sparse task_progress with smaller telemetry must NOT overwrite terminal summary or metrics
        aliasReducer.apply(
            StreamEventPayload(
                eventType: "task_progress",
                taskId: "wf-done-alias",
                summary: "Stale progress",
                sdkTaskUsage: SDKTaskUsage(totalTokens: 1_500, toolUses: 2, durationMs: 2_000)
            ),
            nowMs: 4_000
        )
        #expect(aliasReducer.workflowRuns[0].summary == "Completed all")
        #expect(aliasReducer.workflowRuns[0].totalTokens == 8_000)
        #expect(aliasReducer.workflowRuns[0].totalToolCalls == 12)
        #expect(aliasReducer.workflowRuns[0].durationMs == 9_000)

        // Distinct execution (new runId) resets old completedAt, error, and agents
        aliasReducer.apply(
            StreamEventPayload(
                eventType: "task_progress",
                taskId: "wf-done-alias",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-done-alias",
                    runId: "exec-2",
                    workflowName: "alias-wf",
                    summary: "Fresh retry",
                    status: "running",
                    startTime: 5_000,
                    agents: []
                )
            ),
            nowMs: 5_000
        )
        #expect(aliasReducer.workflowRuns[0].runId == "exec-2")
        #expect(aliasReducer.workflowRuns[0].status == "running")
        #expect(aliasReducer.workflowRuns[0].completedAt == nil)
        #expect(aliasReducer.workflowRuns[0].agents.isEmpty)

        // Distinct execution with unknown nested status + active taskPatch("running") activates the new execution
        aliasReducer.apply(
            StreamEventPayload(
                eventType: "task_notification",
                taskId: "wf-done-alias",
                taskStatus: "failed",
                summary: "Exec-2 failed"
            ),
            nowMs: 5_500
        )
        aliasReducer.apply(
            StreamEventPayload(
                eventType: "task_updated",
                taskId: "wf-done-alias",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-done-alias",
                    runId: "exec-3",
                    workflowName: "alias-wf",
                    summary: "Fresh exec-3",
                    status: "unknown"
                ),
                taskPatch: StreamTaskPatch(status: "running")
            ),
            nowMs: 6_000
        )
        #expect(aliasReducer.workflowRuns[0].runId == "exec-3")
        #expect(aliasReducer.workflowRuns[0].status == "running")
        #expect(aliasReducer.hasActiveWorkflowRuns == true)

        // Delayed failure notification for older distinct execution (earlier startTime) with buffered old toolUseId must NOT touch exec-3
        aliasReducer.apply(
            StreamEventPayload(eventType: "task_notification", taskId: "tu-exec1-old", taskStatus: "failed", summary: "Buffered old fail"),
            nowMs: 6_500
        )
        aliasReducer.apply(
            StreamEventPayload(
                eventType: "task_notification",
                toolUseId: "tu-exec1-old",
                taskId: "wf-done-alias",
                taskStatus: "failed",
                summary: "Delayed exec-1 failure",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-done-alias",
                    runId: "exec-1",
                    workflowName: "alias-wf",
                    summary: "Old failure",
                    status: "failed",
                    startTime: 1_000,
                    toolUseId: "tu-exec1-old"
                )
            ),
            nowMs: 7_000
        )
        #expect(aliasReducer.workflowRuns[0].runId == "exec-3")
        #expect(aliasReducer.workflowRuns[0].status == "running")
        #expect(aliasReducer.workflowRuns[0].toolUseId == nil)

        // New distinct execution does NOT inherit previous execution's toolUseId so delayed old-toolUseId notification cannot settle it
        var reuseReducer = StreamTurnReducer()
        reuseReducer.apply(
            StreamEventPayload(
                eventType: "task_start", toolUseId: "tu-old-exec", taskId: "wf-reuse", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-reuse", runId: "exec-old", summary: "Old", status: "running", startTime: 1_000, toolUseId: "tu-old-exec")
            ),
            nowMs: 1_000
        )
        reuseReducer.apply(
            StreamEventPayload(
                eventType: "task_progress", taskId: "wf-reuse", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-reuse", runId: "exec-new", summary: "New", status: "running", startTime: 5_000)
            ),
            nowMs: 5_000
        )
        reuseReducer.apply(
            StreamEventPayload(eventType: "task_notification", taskId: "tu-old-exec", taskStatus: "failed", summary: "Old failed"),
            nowMs: 6_000
        )
        // Delayed sparse notification carrying BOTH reused canonical taskId AND retired old toolUseId must also be rejected
        reuseReducer.apply(
            StreamEventPayload(
                eventType: "task_notification", toolUseId: "tu-old-exec", taskId: "wf-reuse", taskStatus: "failed", summary: "Old sparse fail"
            ),
            nowMs: 6_500
        )
        #expect(reuseReducer.workflowRuns[0].runId == "exec-new")
        #expect(reuseReducer.workflowRuns[0].status == "running")
        #expect(reuseReducer.workflowRuns[0].toolUseId == nil)

        // Delayed snapshot for older distinct execution linking a failed provisional run must NOT mutate newer running execution
        var snapOlder = StreamTurnReducer()
        snapOlder.workflowRuns = [
            WorkflowRunSnapshot(taskId: "tu-stale-prov", summary: "Failed prov", status: "failed", toolUseId: "tu-stale-prov"),
            WorkflowRunSnapshot(taskId: "wf-fresh-canon", runId: "exec-new-2", summary: "Running new", status: "running", startTime: 5_000),
        ]
        snapOlder.applySnapshot(
            StreamSnapshotPayload(
                taskStates: [
                    StreamSnapshotTaskState(
                        id: "wf-fresh-canon", title: "Old snap", status: "failed", taskType: "local_workflow",
                        workflowRun: WorkflowRunSnapshot(
                            taskId: "wf-fresh-canon", runId: "exec-old-1", summary: "Old failed", status: "failed",
                            startTime: 1_000, toolUseId: "tu-stale-prov"
                        )
                    ),
                ]
            ),
            nowMs: 6_000
        )
        #expect(snapOlder.workflowRuns.first(where: { $0.taskId == "wf-fresh-canon" })?.runId == "exec-new-2")
        #expect(snapOlder.workflowRuns.first(where: { $0.taskId == "wf-fresh-canon" })?.status == "running")

        // Snapshot replacing older execution retires its toolUseId, AND linking provisional B against canonical A collapses to 1 clean B entry
        var snapRetire = StreamTurnReducer()
        snapRetire.workflowRuns = [
            WorkflowRunSnapshot(taskId: "wf-sr", runId: "exec-A", summary: "Old A", status: "failed", startTime: 1_000, error: "Old boom", toolUseId: "tu-A"),
            WorkflowRunSnapshot(taskId: "tu-B", runId: nil, summary: "Prov B", status: "running", startTime: 5_000, toolUseId: "tu-B"),
        ]
        snapRetire.applySnapshot(
            StreamSnapshotPayload(
                taskStates: [
                    StreamSnapshotTaskState(
                        id: "wf-sr", title: "New B", status: "running", taskType: "local_workflow",
                        workflowRun: WorkflowRunSnapshot(
                            taskId: "wf-sr", runId: "exec-B", summary: "Running B", status: "running",
                            startTime: 5_000, toolUseId: "tu-B"
                        )
                    ),
                ]
            ),
            nowMs: 5_500
        )
        #expect(snapRetire.workflowRuns.count == 1)
        #expect(snapRetire.workflowRuns[0].taskId == "wf-sr")
        #expect(snapRetire.workflowRuns[0].runId == "exec-B")
        #expect(snapRetire.workflowRuns[0].error == nil)
        // Delayed sparse notification carrying retired tu-A + reused wf-sr, OR retired tu-A as taskId alone (live & snapshot), must be rejected
        snapRetire.apply(
            StreamEventPayload(eventType: "task_notification", toolUseId: "tu-A", taskId: "wf-sr", taskStatus: "failed", summary: "Old A fail"),
            nowMs: 6_000
        )
        snapRetire.apply(
            StreamEventPayload(eventType: "task_progress", taskId: "tu-A", taskType: "local_workflow", summary: "Ghost A"),
            nowMs: 6_100
        )
        snapRetire.applySnapshot(
            StreamSnapshotPayload(taskStates: [StreamSnapshotTaskState(id: "tu-A", title: "Ghost", status: "running", taskType: "local_workflow")]),
            nowMs: 6_200
        )
        #expect(snapRetire.workflowRuns.count == 1)
        #expect(snapRetire.workflowRuns[0].status == "running")

        // Older provisional execution linked via sparse event (no workflowRun) must NOT drop newer canonical run
        var olderProvLink = StreamTurnReducer()
        olderProvLink.workflowRuns = [
            WorkflowRunSnapshot(taskId: "tu-older", runId: "exec-1", summary: "Old", status: "failed", startTime: 1_000, toolUseId: "tu-older"),
            WorkflowRunSnapshot(taskId: "wf-newer", runId: "exec-2", summary: "New", status: "running", startTime: 5_000, toolUseId: "tu-newer"),
        ]
        olderProvLink.apply(
            StreamEventPayload(eventType: "task_notification", toolUseId: "tu-older", taskId: "wf-newer", taskStatus: "failed", summary: "Old fail"),
            nowMs: 6_000
        )
        #expect(olderProvLink.workflowRuns.count == 1)
        #expect(olderProvLink.workflowRuns[0].runId == "exec-2")
        #expect(olderProvLink.workflowRuns[0].status == "running")
        #expect(olderProvLink.workflowRuns[0].toolUseId == "tu-newer")

        // After provisional toolUseId -> canonical taskId promotion, sparse notification carrying only provisional ID in taskId still matches
        var promoSparse = StreamTurnReducer()
        promoSparse.apply(
            StreamEventPayload(
                eventType: "task_start",
                toolUseId: "tu-promo-sparse",
                taskId: "wf-canon-sparse",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-canon-sparse", workflowName: "promo", summary: "Running", status: "running", toolUseId: "tu-promo-sparse"
                )
            ),
            nowMs: 1_000
        )
        promoSparse.apply(
            StreamEventPayload(
                eventType: "task_notification",
                taskId: "tu-promo-sparse",
                taskStatus: "completed",
                summary: "Done via provisional ID"
            ),
            nowMs: 2_000
        )
        #expect(promoSparse.workflowRuns.count == 1)
        #expect(promoSparse.workflowRuns[0].taskId == "wf-canon-sparse")
        #expect(promoSparse.workflowRuns[0].status == "completed")

        // Snapshot updatedAt restores workflowLastActivityByTaskId
        var snapReducer = StreamTurnReducer()
        snapReducer.applySnapshot(
            StreamSnapshotPayload(
                taskStates: [
                    StreamSnapshotTaskState(
                        id: "wf-snap-act",
                        title: "Snap",
                        status: "running",
                        taskType: "local_workflow",
                        updatedAt: 1_760_000_042_000
                    ),
                ]
            ),
            nowMs: 1_760_000_050_000
        )
        #expect(snapReducer.workflowLastActivityByTaskId["wf-snap-act"] == 1_760_000_042)
    }

    @Test("Monotonic provisional promotion replays earlier buffered failure, sparse starts default to running, and nested task events are ignored")
    func monotonicPromotionSparseStartAndNestedTaskGuard() {
        var reducer = StreamTurnReducer()
        // Monotonically increasing timestamps: 1000 -> 2000 -> 3000
        reducer.apply(
            StreamEventPayload(
                eventType: "task_start",
                toolUseId: "tu-mono-1",
                taskType: "local_workflow",
                workflowName: "mono-wf"
            ),
            nowMs: 1_000
        )
        reducer.apply(
            StreamEventPayload(
                eventType: "task_notification",
                taskId: "wf-mono-canon",
                taskStatus: "failed",
                summary: "Failed earlier"
            ),
            nowMs: 2_000
        )
        // Linking frame arrives LATER (3000ms) with blank nested taskId and outer taskId
        reducer.apply(
            StreamEventPayload(
                eventType: "task_progress",
                toolUseId: "tu-mono-1",
                taskId: "wf-mono-canon",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "",
                    workflowName: "mono-wf",
                    summary: "Working",
                    status: "running",
                    toolUseId: "tu-mono-1"
                )
            ),
            nowMs: 3_000
        )
        #expect(reducer.workflowRuns.count == 1)
        #expect(reducer.workflowRuns[0].taskId == "wf-mono-canon")
        #expect(reducer.workflowRuns[0].status == "failed")

        // Sparse task_start with unknown nested status defaults to running
        var startReducer = StreamTurnReducer()
        startReducer.apply(
            StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-sparse-start",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-sparse-start",
                    summary: "Starting",
                    status: "unknown"
                )
            ),
            nowMs: 1_000
        )
        #expect(startReducer.workflowRuns.first?.status == "running")

        // Nested child task events must NOT mutate main reducer workflows or steps
        var nestedReducer = StreamTurnReducer()
        nestedReducer.apply(StreamEventPayload(eventType: "thinking_start"), nowMs: 1_000)
        nestedReducer.apply(
            StreamEventPayload(
                eventType: "task_started",
                taskId: "wf-child-1",
                parentToolUseId: "toolu_parent",
                isNested: true,
                taskType: "local_workflow",
                workflowName: "child-wf"
            ),
            nowMs: 1_500
        )
        #expect(nestedReducer.workflowRuns.isEmpty)
        #expect(nestedReducer.isThinkingActive == true)
        #expect(nestedReducer.steps.filter { $0.kind == .task }.isEmpty)
    }

    @Test("Linking frame coalesces separate provisional toolUseId and canonical taskId workflow entries")
    func linkingFrameCoalescesSeparateProvisionalAndCanonicalRuns() {
        var reducer = StreamTurnReducer()
        reducer.apply(
            StreamEventPayload(
                eventType: "task_start",
                toolUseId: "tu-coalesce-1",
                taskType: "local_workflow",
                workflowName: "coalesce-wf"
            ),
            nowMs: 1_000
        )
        reducer.apply(
            StreamEventPayload(
                eventType: "task_progress",
                taskId: "wf-coalesce-canon",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-coalesce-canon",
                    workflowName: "coalesce-wf",
                    summary: "Canonical progress",
                    status: "running"
                )
            ),
            nowMs: 2_000
        )
        #expect(reducer.workflowRuns.count == 2)

        // Linking frame carries BOTH canonical taskId and provisional toolUseId -> must coalesce to 1 run
        reducer.apply(
            StreamEventPayload(
                eventType: "task_progress",
                toolUseId: "tu-coalesce-1",
                taskId: "wf-coalesce-canon",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-coalesce-canon",
                    workflowName: "coalesce-wf",
                    summary: "Linked",
                    status: "completed",
                    toolUseId: "tu-coalesce-1"
                )
            ),
            nowMs: 3_000
        )
        #expect(reducer.workflowRuns.count == 1)
        #expect(reducer.workflowRuns[0].taskId == "wf-coalesce-canon")
        #expect(reducer.workflowRuns[0].toolUseId == "tu-coalesce-1")
        #expect(reducer.workflowRuns[0].status == "completed")

        // Snapshot recovery also coalesces separate provisional + canonical runs, and finish settles unknown status
        var snapCoalesce = StreamTurnReducer()
        snapCoalesce.workflowRuns = [
            WorkflowRunSnapshot(taskId: "tu-snap-c", summary: "Prov", status: "unknown", toolUseId: "tu-snap-c"),
            WorkflowRunSnapshot(taskId: "wf-snap-c", summary: "Canon", status: "unknown", agents: [WorkflowAgentSnapshot(index: 0, label: "a", state: "running")]),
        ]
        snapCoalesce.applySnapshot(
            StreamSnapshotPayload(
                taskStates: [
                    StreamSnapshotTaskState(
                        id: "wf-snap-c",
                        title: "Snap",
                        status: "unknown",
                        taskType: "local_workflow",
                        workflowRun: WorkflowRunSnapshot(taskId: "wf-snap-c", summary: "Linked", status: "unknown", toolUseId: "tu-snap-c")
                    ),
                ]
            ),
            nowMs: 4_000
        )
        #expect(snapCoalesce.workflowRuns.count == 1)
        snapCoalesce.finish(at: 5_000)
        #expect(snapCoalesce.workflowRuns[0].status == "completed")
        #expect(snapCoalesce.workflowRuns[0].agents.first?.state == "done")
    }

    @Test("Decoded sparse agent with missing state settles consistently across finish, fail, and interrupt")
    func decodedSparseAgentWithMissingStateSettlesAcrossTerminalPaths() throws {
        let decodedRun = try JSONDecoder().decode(
            WorkflowRunSnapshot.self,
            from: Data(#"""
            {
              "taskId": "wf-sparse-state",
              "summary": "Running",
              "status": "running",
              "agents": [{ "index": 0, "label": "worker" }]
            }
            """#.utf8)
        )
        #expect(decodedRun.agents.first?.state == "unknown")

        var rFinish = StreamTurnReducer()
        rFinish.workflowRuns = [decodedRun]
        rFinish.finish(at: 2_000)
        #expect(rFinish.workflowRuns.first?.agents.first?.state == "done")

        var rFail = StreamTurnReducer()
        rFail.workflowRuns = [decodedRun]
        rFail.fail(at: 2_000)
        #expect(rFail.workflowRuns.first?.agents.first?.state == "failed")

        var rStop = StreamTurnReducer()
        rStop.workflowRuns = [decodedRun]
        rStop.freezeForInterrupt(at: 2_000)
        #expect(rStop.workflowRuns.first?.agents.first?.state == "stopped")

        // Terminal reconnect snapshot with stale running agent preserves live genuinely-failed agent
        // AND authoritative terminal notification replaces inferred agent's completedAt timestamp
        var snapPreserve = StreamTurnReducer()
        snapPreserve.workflowRuns = [
            WorkflowRunSnapshot(
                taskId: "wf-snap-preserve",
                summary: "Running",
                status: "running",
                agents: [
                    WorkflowAgentSnapshot(index: 0, label: "a1", agentId: "ag-1", state: "failed", completedAt: 1_500),
                    WorkflowAgentSnapshot(index: 1, label: "a2", agentId: "ag-2", state: "running"),
                ]
            ),
        ]
        snapPreserve.applySnapshot(
            StreamSnapshotPayload(
                taskStates: [
                    StreamSnapshotTaskState(
                        id: "wf-snap-preserve",
                        title: "Done",
                        status: "completed",
                        taskType: "local_workflow",
                        workflowRun: WorkflowRunSnapshot(
                            taskId: "wf-snap-preserve",
                            summary: "Completed",
                            status: "completed",
                            completedAt: 5_000,
                            agents: [
                                WorkflowAgentSnapshot(index: 0, label: "a1", agentId: "ag-1", state: "running"),
                                WorkflowAgentSnapshot(index: 1, label: "a2", agentId: "ag-2", state: "running"),
                            ]
                        )
                    ),
                ]
            ),
            nowMs: 5_000
        )
        #expect(snapPreserve.workflowRuns.first?.agents.first(where: { $0.agentId == "ag-1" })?.state == "failed")
        #expect(snapPreserve.workflowRuns.first?.agents.first(where: { $0.agentId == "ag-1" })?.completedAt == 1_500)
        #expect(snapPreserve.workflowRuns.first?.agents.first(where: { $0.agentId == "ag-2" })?.state == "done")
        #expect(snapPreserve.workflowRuns.first?.agents.first(where: { $0.agentId == "ag-2" })?.completedAt == 5_000)

        // Reconnect resumes the reducer; authoritative notification then replaces synthetic completedAt with authoritative time
        rStop.start(startedAt: Date(timeIntervalSince1970: 1))
        rStop.apply(
            StreamEventPayload(
                eventType: "task_notification",
                taskId: "wf-sparse-state",
                taskStatus: "completed",
                summary: "Authoritative done"
            ),
            nowMs: 9_000
        )
        #expect(rStop.workflowRuns.first?.completedAt == 9_000)
        #expect(rStop.workflowRuns.first?.agents.first?.state == "done")
        #expect(rStop.workflowRuns.first?.agents.first?.completedAt == 9_000)

        // Sparse nested update with unknown status after synthetic interrupt preserves inferred agent provenance so active patch still revives it
        var rNested = StreamTurnReducer()
        rNested.workflowRuns = [decodedRun]
        rNested.freezeForInterrupt(at: 2_000)
        rNested.start(startedAt: Date(timeIntervalSince1970: 1))
        rNested.apply(
            StreamEventPayload(
                eventType: "task_updated",
                taskId: "wf-sparse-state",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-sparse-state",
                    summary: "Sparse",
                    status: "unknown",
                    agents: [WorkflowAgentSnapshot(index: 0, label: "worker", state: "running")]
                )
            ),
            nowMs: 3_000
        )
        rNested.apply(
            StreamEventPayload(
                eventType: "task_updated",
                taskId: "wf-sparse-state",
                taskPatch: StreamTaskPatch(status: "running")
            ),
            nowMs: 4_000
        )
        #expect(rNested.workflowRuns.first?.status == "running")
        #expect(rNested.workflowRuns.first?.completedAt == nil)
        #expect(rNested.hasActiveWorkflowRuns == true)
        #expect(rNested.workflowRuns.first?.agents.first?.state == "running")
        #expect(rNested.workflowRuns.first?.agents.first?.completedAt == nil)

        rNested.freezeForInterrupt(at: 5_000)
        rNested.start(startedAt: Date(timeIntervalSince1970: 1))
        rNested.apply(
            StreamEventPayload(
                eventType: "task_notification",
                taskId: "wf-sparse-state",
                taskStatus: "completed",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-sparse-state",
                    summary: "Nested done",
                    status: "completed",
                    agents: [WorkflowAgentSnapshot(index: 0, label: "worker", state: "done")]
                )
            ),
            nowMs: 11_000
        )
        #expect(rNested.workflowRuns.first?.completedAt == 11_000)
        #expect(rNested.workflowRuns.first?.agents.first?.state == "done")
        #expect(rNested.workflowRuns.first?.agents.first?.completedAt == 11_000)
    }
}
