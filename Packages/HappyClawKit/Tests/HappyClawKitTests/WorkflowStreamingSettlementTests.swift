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
                thinkingStartedAt: 1e20,
                isThinking: true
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
        // Delayed sparse notification for older execution carrying newly seen stale alias must retire that alias
        // so a follow-up sparse notification with that alias does not settle exec-3 or its .task step
        aliasReducer.apply(
            StreamEventPayload(
                eventType: "task_notification",
                toolUseId: "tu-exec1-old",
                taskId: "wf-done-alias",
                taskStatus: "failed",
                summary: "Follow-up sparse fail"
            ),
            nowMs: 7_500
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
        // Delayed sparse notification carrying BOTH reused canonical taskId AND retired old toolUseId,
        // OR carrying retired runId without startTime/toolUseId (live & snapshot), must be rejected
        reuseReducer.apply(
            StreamEventPayload(
                eventType: "task_notification", toolUseId: "tu-old-exec", taskId: "wf-reuse", taskStatus: "failed", summary: "Old sparse fail"
            ),
            nowMs: 6_500
        )
        reuseReducer.apply(
            StreamEventPayload(
                eventType: "task_notification",
                taskId: "wf-reuse",
                taskStatus: "failed",
                summary: "Timestamp-less old run fail",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-reuse", runId: "exec-old", summary: "Old failed", status: "failed", startTime: nil
                )
            ),
            nowMs: 6_600
        )
        reuseReducer.applySnapshot(
            StreamSnapshotPayload(
                taskStates: [
                    StreamSnapshotTaskState(
                        id: "wf-reuse", title: "Old snap", status: "failed", taskType: "local_workflow",
                        workflowRun: WorkflowRunSnapshot(
                            taskId: "wf-reuse", runId: "exec-old", summary: "Old failed", status: "failed", startTime: nil
                        )
                    ),
                ]
            ),
            nowMs: 6_700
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
        #expect(snapOlder.workflowRuns.count == 1)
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
        // Delayed sparse notification carrying retired tu-A + reused wf-sr, OR retired tu-A as taskId alone (live task_start/progress & snapshot),
        // must be rejected without appending a ghost .task step
        snapRetire.apply(
            StreamEventPayload(eventType: "task_notification", toolUseId: "tu-A", taskId: "wf-sr", taskStatus: "failed", summary: "Old A fail"),
            nowMs: 6_000
        )
        snapRetire.apply(
            StreamEventPayload(eventType: "task_start", taskId: "tu-A", summary: "Ghost start A", taskType: "local_workflow"),
            nowMs: 6_050
        )
        snapRetire.apply(
            StreamEventPayload(eventType: "task_progress", taskId: "tu-A", summary: "Ghost A", taskType: "local_workflow"),
            nowMs: 6_100
        )
        snapRetire.applySnapshot(
            StreamSnapshotPayload(taskStates: [StreamSnapshotTaskState(id: "tu-A", title: "Ghost", status: "running", taskType: "local_workflow")]),
            nowMs: 6_200
        )
        #expect(snapRetire.workflowRuns.count == 1)
        #expect(snapRetire.workflowRuns[0].status == "running")
        #expect(snapRetire.steps.filter { $0.kind == .task && $0.taskId == "tu-A" }.isEmpty)

        // Older provisional execution started via real task_start (creating a generic .task step) linked via sparse event
        // must NOT drop newer canonical run, must remove the retired provisional .task step, and must block replays
        var olderProvLink = StreamTurnReducer()
        olderProvLink.apply(
            StreamEventPayload(
                eventType: "task_start", taskId: "tu-older", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "tu-older", runId: "exec-1", summary: "Old", status: "failed", startTime: 1_000, toolUseId: nil)
            ),
            nowMs: 1_000
        )
        olderProvLink.apply(
            StreamEventPayload(
                eventType: "task_start", toolUseId: "tu-newer", taskId: "wf-newer", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-newer", runId: "exec-2", summary: "New", status: "running", startTime: 5_000, toolUseId: "tu-newer")
            ),
            nowMs: 5_000
        )
        olderProvLink.apply(
            StreamEventPayload(eventType: "task_notification", toolUseId: "tu-older", taskId: "wf-newer", taskStatus: "failed", summary: "Old fail"),
            nowMs: 6_000
        )
        olderProvLink.apply(
            StreamEventPayload(eventType: "task_start", taskId: "tu-older", summary: "Ghost replay", taskType: "local_workflow"),
            nowMs: 6_100
        )
        #expect(olderProvLink.workflowRuns.count == 1)
        #expect(olderProvLink.workflowRuns[0].runId == "exec-2")
        #expect(olderProvLink.workflowRuns[0].status == "running")
        #expect(olderProvLink.workflowRuns[0].toolUseId == "tu-newer")
        #expect(olderProvLink.steps.filter { $0.kind == .task && $0.taskId == "tu-older" }.isEmpty)
        #expect(olderProvLink.steps.first(where: { $0.kind == .task && $0.taskId == "wf-newer" })?.status == .running)

        // Canonical-linking direction (`incRun == cRun`, older `pRun != cRun`) retires displaced provisional runId
        var canonLink = StreamTurnReducer()
        canonLink.workflowRuns = [
            WorkflowRunSnapshot(taskId: "tu-disp", runId: "exec-disp-old", summary: "Old", status: "failed", startTime: 1_000, toolUseId: "tu-disp"),
            WorkflowRunSnapshot(taskId: "wf-disp", runId: "exec-disp-new", summary: "New", status: "running", startTime: 5_000),
        ]
        canonLink.apply(
            StreamEventPayload(
                eventType: "task_progress", toolUseId: "tu-disp", taskId: "wf-disp",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-disp", runId: "exec-disp-new", summary: "Linked new", status: "running", startTime: 5_000, toolUseId: "tu-disp"
                )
            ),
            nowMs: 5_500
        )
        canonLink.apply(
            StreamEventPayload(
                eventType: "task_notification", taskId: "wf-disp", taskStatus: "failed", summary: "Displaced old fail",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-disp", runId: "exec-disp-old", summary: "Old fail", status: "failed", startTime: nil)
            ),
            nowMs: 6_000
        )
        #expect(canonLink.workflowRuns.count == 1)
        #expect(canonLink.workflowRuns[0].runId == "exec-disp-new")
        #expect(canonLink.workflowRuns[0].status == "running")

        // Provisional run lacking toolUseId promotes cleanly when linking frame supplies toolUseId,
        // and three-way conflict (canonical A + provisional B + newer linking C) collapses cleanly to C
        var provNoTool = StreamTurnReducer()
        provNoTool.workflowRuns = [
            WorkflowRunSnapshot(taskId: "tu-notool", summary: "Prov", status: "running", toolUseId: nil),
        ]
        provNoTool.apply(
            StreamEventPayload(
                eventType: "task_progress", toolUseId: "tu-notool", taskId: "wf-promoted-canon",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-promoted-canon", summary: "Linked", status: "running", toolUseId: "tu-notool"
                )
            ),
            nowMs: 1_000
        )
        #expect(provNoTool.workflowRuns.count == 1)
        #expect(provNoTool.workflowRuns[0].taskId == "wf-promoted-canon")

        var threeWay = StreamTurnReducer()
        threeWay.workflowRuns = [
            WorkflowRunSnapshot(taskId: "wf-3w", runId: "exec-A", summary: "A", status: "failed", startTime: 1_000),
            WorkflowRunSnapshot(taskId: "tu-3w", runId: "exec-B", summary: "B", status: "failed", startTime: 2_000, toolUseId: "tu-3w"),
        ]
        threeWay.apply(
            StreamEventPayload(
                eventType: "task_progress", toolUseId: "tu-3w", taskId: "wf-3w",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-3w", runId: "exec-C", summary: "C running", status: "running", startTime: 5_000, toolUseId: "tu-3w"
                )
            ),
            nowMs: 5_000
        )
        #expect(threeWay.workflowRuns.count == 1)
        #expect(threeWay.workflowRuns[0].runId == "exec-C")
        #expect(threeWay.workflowRuns[0].status == "running")

        // Three-way conflict where provisional B (5000) is newest against canonical A (2000) and stale linking C (1000)
        // promotes B cleanly, retires A and C, and preserves B's toolUseId alias
        var provNewest = StreamTurnReducer()
        provNewest.workflowRuns = [
            WorkflowRunSnapshot(taskId: "wf-pn", runId: "exec-A", summary: "A", status: "failed", startTime: 2_000),
            WorkflowRunSnapshot(taskId: "tu-pn", runId: "exec-B", summary: "B newest", status: "running", startTime: 5_000, toolUseId: "tu-pn"),
        ]
        provNewest.apply(
            StreamEventPayload(
                eventType: "task_notification", toolUseId: "tu-pn", taskId: "wf-pn", taskStatus: "failed", summary: "C oldest",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-pn", runId: "exec-C", summary: "C", status: "failed", startTime: 1_000, toolUseId: "tu-pn"
                )
            ),
            nowMs: 6_000
        )
        #expect(provNewest.workflowRuns.count == 1)
        #expect(provNewest.workflowRuns[0].taskId == "wf-pn")
        #expect(provNewest.workflowRuns[0].runId == "exec-B")
        #expect(provNewest.workflowRuns[0].status == "running")
        #expect(provNewest.workflowRuns[0].toolUseId == "tu-pn")

        // Reordered [canonical A@2000, sparse fail on tu-rec, stale linking C@1000, newest provisional B@5000]:
        // retiring tu-rec purges the buffered sparse fail so B reclaims tu-rec cleanly and stays running
        var reorderedReclaim = StreamTurnReducer()
        reorderedReclaim.workflowRuns = [
            WorkflowRunSnapshot(taskId: "wf-rec", runId: "exec-A", summary: "A", status: "running", startTime: 2_000),
        ]
        reorderedReclaim.apply(
            StreamEventPayload(
                eventType: "task_notification", toolUseId: "tu-rec", taskId: "tu-rec", taskStatus: "failed", summary: "Sparse C fail"
            ),
            nowMs: 2_500
        )
        reorderedReclaim.apply(
            StreamEventPayload(
                eventType: "task_notification", toolUseId: "tu-rec", taskId: "wf-rec", taskStatus: "failed", summary: "Stale C",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-rec", runId: "exec-C", summary: "C", status: "failed", startTime: 1_000, toolUseId: "tu-rec")
            ),
            nowMs: 3_000
        )
        reorderedReclaim.apply(
            StreamEventPayload(
                eventType: "task_start", toolUseId: "tu-rec", taskId: "tu-rec", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "tu-rec", runId: "exec-B", summary: "Newest B", status: "running", startTime: 5_000, toolUseId: "tu-rec")
            ),
            nowMs: 5_000
        )
        #expect(reorderedReclaim.workflowRuns.contains(where: { $0.runId == "exec-B" && $0.status == "running" }))
        // Replaying retired C (without startTime, live and via snapshot) AFTER B reclaimed tu-rec
        // must NOT delete B or re-retire tu-rec
        reorderedReclaim.apply(
            StreamEventPayload(
                eventType: "task_notification", toolUseId: "tu-rec", taskId: "wf-rec", taskStatus: "failed", summary: "Replay C",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-rec", runId: "exec-C", summary: "C", status: "failed", startTime: nil, toolUseId: "tu-rec")
            ),
            nowMs: 5_500
        )
        reorderedReclaim.applySnapshot(
            StreamSnapshotPayload(
                taskStates: [StreamSnapshotTaskState(
                    id: "wf-rec",
                    title: "C snap",
                    status: "failed",
                    taskType: "local_workflow",
                    workflowRun: WorkflowRunSnapshot(taskId: "wf-rec", runId: "exec-C", summary: "C snap", status: "failed", startTime: nil, toolUseId: "tu-rec")
                )]
            ),
            nowMs: 5_600
        )
        #expect(reorderedReclaim.workflowRuns.contains(where: { $0.runId == "exec-B" && $0.status == "running" }))
        #expect(reorderedReclaim.retiredWorkflowToolUseIds["tu-rec"] == nil)

        // RunId-less provisional (even with a newer local startTime 7000) + newer canonical A@5000 + delayed linking C@1000
        // must reject stale C, keep A, and retire tu-nrp at C's known timestamp (1000) so D@6000 can still reclaim tu-nrp
        var noRunIdProv = StreamTurnReducer()
        noRunIdProv.workflowRuns = [
            WorkflowRunSnapshot(taskId: "wf-nrp", runId: "exec-A", summary: "A newest", status: "running", startTime: 5_000),
            WorkflowRunSnapshot(taskId: "tu-nrp", runId: nil, summary: "Prov no runId", status: "running", startTime: 7_000, toolUseId: "tu-nrp"),
        ]
        noRunIdProv.apply(
            StreamEventPayload(
                eventType: "task_notification", toolUseId: "tu-nrp", taskId: "wf-nrp", taskStatus: "failed", summary: "Stale C",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-nrp", runId: "exec-C", summary: "Stale C", status: "failed", startTime: 1_000, toolUseId: "tu-nrp")
            ),
            nowMs: 6_000
        )
        #expect(noRunIdProv.workflowRuns.count == 1)
        #expect(noRunIdProv.workflowRuns[0].runId == "exec-A")
        #expect(noRunIdProv.workflowRuns[0].status == "running")
        #expect(noRunIdProv.retiredWorkflowToolUseIds["tu-nrp"] == 1_000)
        noRunIdProv.apply(
            StreamEventPayload(
                eventType: "task_start", toolUseId: "tu-nrp", taskId: "tu-nrp", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "tu-nrp", runId: "exec-D", summary: "Newer D", status: "running", startTime: 6_000, toolUseId: "tu-nrp")
            ),
            nowMs: 6_500
        )
        #expect(noRunIdProv.workflowRuns.contains(where: { $0.runId == "exec-D" && $0.status == "running" }))
        #expect(noRunIdProv.retiredWorkflowToolUseIds["tu-nrp"] == nil)

        // Inverse canonLink (incoming startTime nil -> fallback to canonical A@2000; plus synthesized canonical A@6000
        // overridden by authoritative incoming A@2000) must promote newer B@5000 to canonical taskId and retire A
        for (canonStart, incStart) in [(2_000.0, nil as TimeInterval?), (6_000.0, 2_000.0)] {
            var invCanonLink = StreamTurnReducer()
            invCanonLink.workflowRuns = [
                WorkflowRunSnapshot(taskId: "wf-inv", runId: "exec-A", summary: "A old", status: "running", startTime: canonStart),
                WorkflowRunSnapshot(taskId: "tu-inv", runId: "exec-B", summary: "B newest", status: "running", startTime: 5_000, toolUseId: "tu-inv"),
            ]
            invCanonLink.apply(
                StreamEventPayload(
                    eventType: "task_notification", toolUseId: "tu-inv", taskId: "wf-inv", taskStatus: "failed", summary: "Stale A link",
                    workflowRun: WorkflowRunSnapshot(taskId: "wf-inv", runId: "exec-A", summary: "Stale A", status: "failed", startTime: incStart, toolUseId: "tu-inv")
                ),
                nowMs: 5_500
            )
            #expect(invCanonLink.workflowRuns.count == 1)
            #expect(invCanonLink.workflowRuns[0].taskId == "wf-inv")
            #expect(invCanonLink.workflowRuns[0].runId == "exec-B")
            #expect(invCanonLink.workflowRuns[0].status == "running")
            #expect(invCanonLink.retiredWorkflowRunIds["exec-A"] == 2_000)
            invCanonLink.apply(
                StreamEventPayload(eventType: "task_notification", taskId: "wf-inv", taskStatus: "completed", summary: "B done"),
                nowMs: 6_000
            )
            #expect(invCanonLink.workflowRuns[0].status == "completed")
        }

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
}
