import Foundation
import Testing
@testable import HappyClawKit

@Suite("Workflow Live Streaming · Execution Isolation & Reconnect Revival")
struct WorkflowStreamingExecutionIsolationTests {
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

        // Sparse task_progress (no nested workflowRun, no taskPatch) revives a synthetically stopped run & inferred agents after resume
        var rSparseProgress = StreamTurnReducer()
        rSparseProgress.workflowRuns = [decodedRun]
        rSparseProgress.freezeForInterrupt(at: 2_000)
        rSparseProgress.start(startedAt: Date(timeIntervalSince1970: 1))
        rSparseProgress.apply(
            StreamEventPayload(eventType: "task_progress", taskId: "wf-sparse-state", summary: "Resumed scanning"),
            nowMs: 3_500
        )
        #expect(rSparseProgress.workflowRuns.first?.status == "running")
        #expect(rSparseProgress.workflowRuns.first?.completedAt == nil)
        #expect(rSparseProgress.workflowRuns.first?.agents.first?.state == "running")
        #expect(rSparseProgress.workflowRuns.first?.agents.first?.completedAt == nil)

        // Stale running snapshot (whether requested before OR after the workflow's last write) must NOT revive
        // an interrupted workflow, must preserve `isSyntheticallySettled`, and must still allow authoritative completion
        var rStaleSnap = StreamTurnReducer()
        rStaleSnap.start(startedAt: Date(timeIntervalSince1970: 1))
        rStaleSnap.apply(
            StreamEventPayload(
                eventType: "task_start", taskId: "wf-int-snap", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-int-snap", summary: "Running", status: "running")
            ),
            nowMs: 1_000
        )
        rStaleSnap.freezeForInterrupt(at: 2_500)
        // Snapshot requested at T2=2.0s (AFTER workflow's T1=1.0s write, BEFORE T4=2.5s interrupt)
        rStaleSnap.applySnapshot(
            StreamSnapshotPayload(
                taskStates: [
                    StreamSnapshotTaskState(
                        id: "wf-int-snap", title: "Stale", status: "running", taskType: "local_workflow",
                        workflowRun: WorkflowRunSnapshot(taskId: "wf-int-snap", summary: "Stale running", status: "running")
                    ),
                ]
            ),
            requestedAt: Date(timeIntervalSince1970: 2.0),
            nowMs: 3_000
        )
        #expect(rStaleSnap.workflowRuns.first?.status == "stopped")
        #expect(rStaleSnap.workflowRuns.first?.isSyntheticallySettled == true)
        // Subsequent authoritative completed snapshot still overrides the synthetic stop
        rStaleSnap.applySnapshot(
            StreamSnapshotPayload(
                taskStates: [
                    StreamSnapshotTaskState(
                        id: "wf-int-snap", title: "Done", status: "completed", taskType: "local_workflow",
                        workflowRun: WorkflowRunSnapshot(taskId: "wf-int-snap", summary: "Authoritative done", status: "completed", completedAt: 4_000)
                    ),
                ]
            ),
            requestedAt: Date(timeIntervalSince1970: 0.5),
            nowMs: 4_000
        )
        #expect(rStaleSnap.workflowRuns.first?.status == "completed")
        #expect(rStaleSnap.workflowRuns.first?.isSyntheticallySettled == false)

        // Single event carrying authoritative terminal workflowRun + stale running taskPatch keeps terminal status
        var rPatchTerm = StreamTurnReducer()
        rPatchTerm.apply(
            StreamEventPayload(
                eventType: "task_updated",
                taskId: "wf-patch-term",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-patch-term", summary: "Done", status: "completed", completedAt: 4_000),
                taskPatch: StreamTaskPatch(status: "running")
            ),
            nowMs: 4_000
        )
        #expect(rPatchTerm.workflowRuns.first?.status == "completed")
    }
}
