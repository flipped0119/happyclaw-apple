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
}
