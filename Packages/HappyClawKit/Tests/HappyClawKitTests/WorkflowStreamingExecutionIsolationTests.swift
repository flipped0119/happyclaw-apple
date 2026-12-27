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

        // Stale running snapshot requested AFTER workflow's last write (T1) and BEFORE interrupt (T4)
        // must NOT clear `isInterrupted` or revive the workflow; subsequent authoritative completion settles it
        let t0: TimeInterval = 1_760_000_000_000
        var rStaleSnap = StreamTurnReducer()
        rStaleSnap.start(startedAt: Date(timeIntervalSince1970: t0 / 1_000))
        rStaleSnap.apply(
            StreamEventPayload(
                eventType: "task_start", taskId: "wf-int-snap", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-int-snap", summary: "Running", status: "running")
            ),
            nowMs: t0 + 1_000
        )
        rStaleSnap.apply(
            StreamEventPayload(eventType: "task_progress", taskId: "wf-int-new", summary: "Buffered before interrupt"),
            nowMs: t0 + 2_200
        )
        rStaleSnap.freezeForInterrupt(at: t0 + 2_500)
        // Snapshot requested at T2 = t0+2.0s (after T1=t0+1.0s workflow write, before T4=t0+2.5s interrupt)
        // carrying BOTH existing wf-int-snap AND newly discovered active wf-int-new (with buffered progress!) -> both stay stopped
        rStaleSnap.applySnapshot(
            StreamSnapshotPayload(
                taskStates: [
                    StreamSnapshotTaskState(
                        id: "wf-int-snap", title: "Stale", status: "running", taskType: "local_workflow",
                        workflowRun: WorkflowRunSnapshot(taskId: "wf-int-snap", summary: "Stale running", status: "running")
                    ),
                    StreamSnapshotTaskState(
                        id: "wf-int-new", title: "New active", status: "running", taskType: "local_workflow",
                        workflowRun: WorkflowRunSnapshot(taskId: "wf-int-new", summary: "Active", status: "running")
                    ),
                ]
            ),
            requestedAt: Date(timeIntervalSince1970: (t0 + 2_000) / 1_000),
            nowMs: t0 + 3_000
        )
        #expect(rStaleSnap.isInterrupted == true)
        #expect(rStaleSnap.workflowRuns.first(where: { $0.taskId == "wf-int-snap" })?.status == "stopped")
        #expect(rStaleSnap.workflowRuns.first(where: { $0.taskId == "wf-int-snap" })?.isSyntheticallySettled == true)
        #expect(rStaleSnap.workflowRuns.first(where: { $0.taskId == "wf-int-new" })?.status == "stopped")
        #expect(rStaleSnap.workflowRuns.first(where: { $0.taskId == "wf-int-new" })?.isSyntheticallySettled == true)
        // Subsequent authoritative completed snapshot still overrides the synthetic stop
        rStaleSnap.applySnapshot(
            StreamSnapshotPayload(
                taskStates: [
                    StreamSnapshotTaskState(
                        id: "wf-int-snap", title: "Done", status: "completed", taskType: "local_workflow",
                        workflowRun: WorkflowRunSnapshot(taskId: "wf-int-snap", summary: "Authoritative done", status: "completed", completedAt: t0 + 4_000)
                    ),
                ]
            ),
            requestedAt: Date(timeIntervalSince1970: (t0 + 500) / 1_000),
            nowMs: t0 + 4_000
        )
        #expect(rStaleSnap.workflowRuns.first?.status == "completed")
        #expect(rStaleSnap.workflowRuns.first?.isSyntheticallySettled == false)

        // Frozen provisional workflow + buffered canonical failure notification -> stale active linking snapshot
        // promotes provisional ID and replays the buffered authoritative failure without reviving the workflow
        var rFrozenLink = StreamTurnReducer()
        rFrozenLink.start(startedAt: Date(timeIntervalSince1970: t0 / 1_000))
        rFrozenLink.apply(
            StreamEventPayload(eventType: "task_start", toolUseId: "tu-frz-link", taskType: "local_workflow", workflowName: "frz"),
            nowMs: t0 + 1_000
        )
        rFrozenLink.apply(
            StreamEventPayload(eventType: "task_notification", taskId: "wf-frz-canon", taskStatus: "failed", summary: "Authoritative fail"),
            nowMs: t0 + 2_200
        )
        rFrozenLink.freezeForInterrupt(at: t0 + 2_500)
        rFrozenLink.applySnapshot(
            StreamSnapshotPayload(
                taskStates: [
                    StreamSnapshotTaskState(
                        id: "wf-frz-canon", title: "Frz", status: "running", taskType: "local_workflow",
                        workflowRun: WorkflowRunSnapshot(
                            taskId: "wf-frz-canon", workflowName: "frz", summary: "Running", status: "running", toolUseId: "tu-frz-link"
                        )
                    ),
                ]
            ),
            requestedAt: Date(timeIntervalSince1970: (t0 + 2_000) / 1_000),
            nowMs: t0 + 3_000
        )
        #expect(rFrozenLink.workflowRuns.count == 1)
        #expect(rFrozenLink.workflowRuns[0].taskId == "wf-frz-canon")
        #expect(rFrozenLink.workflowRuns[0].status == "failed")
        #expect(rFrozenLink.workflowRuns[0].isSyntheticallySettled == false)

        // Direct forward & reverse merge provenance tests: synthetic survives sparse unknown merge and yields to authoritative terminal
        let syntheticStop = WorkflowRunSnapshot(
            taskId: "wf-dir", summary: "Stopped", status: "stopped", completedAt: t0 + 2_000,
            agents: [WorkflowAgentSnapshot(index: 0, label: "w1", agentId: "ag-1", state: "stopped", completedAt: t0 + 2_000, inferredTerminalState: true)],
            isSyntheticallySettled: true
        )
        let sparseUnknown = WorkflowRunSnapshot(taskId: "wf-dir", summary: "Sparse", status: "unknown")
        let forwardMerged = WorkflowRunSnapshot.merge(
            existing: syntheticStop, incoming: sparseUnknown, fallbackWorkflowName: nil, fallbackToolUseId: nil, nowMs: t0 + 3_000
        )
        let reverseMerged = WorkflowRunSnapshot.merge(
            existing: sparseUnknown, incoming: syntheticStop, fallbackWorkflowName: nil, fallbackToolUseId: nil, nowMs: t0 + 3_000
        )
        #expect(forwardMerged.isSyntheticallySettled == true)
        #expect(reverseMerged.isSyntheticallySettled == true)
        let authoritativeDone = WorkflowRunSnapshot(taskId: "wf-dir", summary: "Done", status: "completed", completedAt: t0 + 5_000, agents: [])
        let syntheticDoesNotBeatAuthoritative = WorkflowRunSnapshot.merge(
            existing: authoritativeDone, incoming: syntheticStop, fallbackWorkflowName: nil, fallbackToolUseId: nil, nowMs: t0 + 6_000
        )
        #expect(syntheticDoesNotBeatAuthoritative.status == "completed")
        #expect(syntheticDoesNotBeatAuthoritative.isSyntheticallySettled == false)
        #expect(syntheticDoesNotBeatAuthoritative.agents.first?.state == "done")
        #expect(syntheticDoesNotBeatAuthoritative.agents.first?.completedAt == t0 + 5_000)
        #expect(syntheticDoesNotBeatAuthoritative.agents.first?.inferredTerminalState == false)

        // Reverse merge where existing authoritative run has an explicit terminal agent without agent-level completedAt
        // must NOT inherit the incoming synthetic stop timestamp
        let authoritativeWithExplicitAgent = WorkflowRunSnapshot(
            taskId: "wf-dir", summary: "Done", status: "completed", completedAt: t0 + 5_000,
            agents: [WorkflowAgentSnapshot(index: 0, label: "w1", agentId: "ag-1", state: "done", completedAt: nil)]
        )
        let reverseExplicit = WorkflowRunSnapshot.merge(
            existing: authoritativeWithExplicitAgent, incoming: syntheticStop,
            fallbackWorkflowName: nil, fallbackToolUseId: nil, nowMs: t0 + 6_000
        )
        #expect(reverseExplicit.agents.first?.state == "done")
        #expect(reverseExplicit.agents.first?.completedAt == t0 + 5_000)
        #expect(reverseExplicit.agents.first?.inferredTerminalState == false)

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

    @Test("Matching canonical/provisional and canonical/incoming executions reconcile startTime without self-retirement")
    func matchingExecutionsReconcileStartTimeWithoutSelfRetirement() {
        // Case 1a: Canonical A@6000 (synthesized) + provisional A@2000 + distinct newer C@5000 ->
        // reconciles A to 2000, promotes C@5000, retires A at 2000.
        var rCanonProvNewerC = StreamTurnReducer()
        rCanonProvNewerC.workflowRuns = [
            WorkflowRunSnapshot(taskId: "wf-cp", runId: "exec-A", summary: "A synth", status: "running", startTime: 6_000),
            WorkflowRunSnapshot(taskId: "tu-cp", runId: "exec-A", summary: "A prov", status: "running", startTime: 2_000, toolUseId: "tu-cp"),
        ]
        rCanonProvNewerC.apply(
            StreamEventPayload(
                eventType: "task_start", toolUseId: "tu-cp", taskId: "wf-cp", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-cp", runId: "exec-C", summary: "C newer", status: "running", startTime: 5_000, toolUseId: "tu-cp")
            ),
            nowMs: 6_500
        )
        #expect(rCanonProvNewerC.workflowRuns.count == 1)
        #expect(rCanonProvNewerC.workflowRuns[0].runId == "exec-C")
        #expect(rCanonProvNewerC.retiredWorkflowRunIds["exec-A"] == 2_000)

        // Case 1b: Canonical A@6000 + provisional A@5000 + older C@1000 ->
        // keeps A active (never retires exec-A!), rejects C, and accepts subsequent exec-A completion.
        var rCanonProvOlderC = StreamTurnReducer()
        rCanonProvOlderC.workflowRuns = [
            WorkflowRunSnapshot(taskId: "wf-cpo", runId: "exec-A", summary: "A canon", status: "running", startTime: 6_000),
            WorkflowRunSnapshot(taskId: "tu-cpo", runId: "exec-A", summary: "A prov", status: "running", startTime: 5_000, toolUseId: "tu-cpo"),
        ]
        rCanonProvOlderC.apply(
            StreamEventPayload(
                eventType: "task_notification", toolUseId: "tu-cpo", taskId: "wf-cpo", taskStatus: "failed", summary: "Old C",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-cpo", runId: "exec-C", summary: "Old C", status: "failed", startTime: 1_000, toolUseId: "tu-cpo")
            ),
            nowMs: 6_500
        )
        #expect(rCanonProvOlderC.workflowRuns.count == 1)
        #expect(rCanonProvOlderC.workflowRuns[0].runId == "exec-A")
        #expect(rCanonProvOlderC.workflowRuns[0].status == "running")
        #expect(rCanonProvOlderC.retiredWorkflowRunIds["exec-A"] == nil)
        #expect(rCanonProvOlderC.retiredWorkflowRunIds["exec-C"] == 1_000)
        rCanonProvOlderC.apply(
            StreamEventPayload(
                eventType: "task_notification", taskId: "wf-cpo", taskStatus: "completed", summary: "A done",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-cpo", runId: "exec-A", summary: "A done", status: "completed", startTime: 5_000)
            ),
            nowMs: 7_000
        )
        #expect(rCanonProvOlderC.workflowRuns[0].status == "completed")

        // Case 2: Canonical A@2000 + incoming A@6000 + provisional B@5000 ->
        // promotes B, retires exec-A ONCE at reconciled 2000 (not 6000), so timestamp-less replay of exec-A
        // on another alias tu-other fences tu-other at 2000 and allows distinct exec-D@5500 to reclaim tu-other.
        var rCanonIncReconcile = StreamTurnReducer()
        rCanonIncReconcile.workflowRuns = [
            WorkflowRunSnapshot(taskId: "wf-ci", runId: "exec-A", summary: "A auth", status: "running", startTime: 2_000),
            WorkflowRunSnapshot(taskId: "tu-ci", runId: "exec-B", summary: "B newest", status: "running", startTime: 5_000, toolUseId: "tu-ci"),
        ]
        rCanonIncReconcile.apply(
            StreamEventPayload(
                eventType: "task_notification", toolUseId: "tu-ci", taskId: "wf-ci", taskStatus: "failed", summary: "A late synth",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-ci", runId: "exec-A", summary: "A late", status: "failed", startTime: 6_000, toolUseId: "tu-ci")
            ),
            nowMs: 6_500
        )
        #expect(rCanonIncReconcile.workflowRuns.count == 1)
        #expect(rCanonIncReconcile.workflowRuns[0].runId == "exec-B")
        #expect(rCanonIncReconcile.retiredWorkflowRunIds["exec-A"] == 2_000)
        // Both timestamp-less AND synthesized-6000 replays of retired exec-A on tu-other must preserve reconciled 2000 fence
        for replayStart in [nil as TimeInterval?, 6_000.0] {
            var rReplay = rCanonIncReconcile
            rReplay.apply(
                StreamEventPayload(
                    eventType: "task_notification", toolUseId: "tu-other", taskId: "wf-ci", taskStatus: "failed", summary: "A replay",
                    workflowRun: WorkflowRunSnapshot(taskId: "wf-ci", runId: "exec-A", summary: "A replay", status: "failed", startTime: replayStart, toolUseId: "tu-other")
                ),
                nowMs: 6_600
            )
            #expect(rReplay.retiredWorkflowToolUseIds["tu-other"] == 2_000)
            rReplay.apply(
                StreamEventPayload(
                    eventType: "task_start", toolUseId: "tu-other", taskId: "tu-other", taskType: "local_workflow",
                    workflowRun: WorkflowRunSnapshot(taskId: "tu-other", runId: "exec-D", summary: "D reclaim", status: "running", startTime: 5_500, toolUseId: "tu-other")
                ),
                nowMs: 6_700
            )
            #expect(rReplay.workflowRuns.contains(where: { $0.runId == "exec-D" && $0.status == "running" }))
        }

        // Case 3: Canonical without runId (@2000) + newer provisional B@5000 + older linking C@3000 ->
        // compares B vs C directly (without canonical@2000 overwriting B's startTime), promotes B, retires C.
        var rNoCanonRunId = StreamTurnReducer()
        rNoCanonRunId.workflowRuns = [
            WorkflowRunSnapshot(taskId: "wf-nc", runId: nil, summary: "Sparse canon", status: "running", startTime: 2_000),
            WorkflowRunSnapshot(taskId: "tu-nc", runId: "exec-B", summary: "B newest", status: "running", startTime: 5_000, toolUseId: "tu-nc"),
        ]
        rNoCanonRunId.apply(
            StreamEventPayload(
                eventType: "task_notification", toolUseId: "tu-nc", taskId: "wf-nc", taskStatus: "failed", summary: "Stale C",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-nc", runId: "exec-C", summary: "Stale C", status: "failed", startTime: 3_000, toolUseId: "tu-nc")
            ),
            nowMs: 5_500
        )
        #expect(rNoCanonRunId.workflowRuns.count == 1)
        #expect(rNoCanonRunId.workflowRuns[0].taskId == "wf-nc")
        #expect(rNoCanonRunId.workflowRuns[0].runId == "exec-B")
        #expect(rNoCanonRunId.workflowRuns[0].status == "running")
        #expect(rNoCanonRunId.retiredWorkflowRunIds["exec-C"] == 3_000)

        // Case 4: Canonical A@5000 + identified provisional B@2000 + runId-less link with synthesized startTime 6000 ->
        // preserves B's known startTime (2000) when retiring B and tu-rl, so exec-D@5500 can reclaim tu-rl.
        var rRunIdLessLink = StreamTurnReducer()
        rRunIdLessLink.workflowRuns = [
            WorkflowRunSnapshot(taskId: "wf-rl", runId: "exec-A", summary: "A canon", status: "running", startTime: 5_000),
            WorkflowRunSnapshot(taskId: "tu-rl", runId: "exec-B", summary: "B prov", status: "running", startTime: 2_000, toolUseId: "tu-rl"),
        ]
        rRunIdLessLink.applySnapshot(
            StreamSnapshotPayload(
                taskStates: [StreamSnapshotTaskState(
                    id: "wf-rl", title: "Link no runId", status: "failed", taskType: "local_workflow",
                    workflowRun: WorkflowRunSnapshot(taskId: "wf-rl", runId: nil, summary: "Link", status: "failed", startTime: 6_000, toolUseId: "tu-rl")
                )]
            ),
            nowMs: 6_000
        )
        #expect(rRunIdLessLink.workflowRuns.count == 1)
        #expect(rRunIdLessLink.workflowRuns[0].runId == "exec-A")
        #expect(rRunIdLessLink.retiredWorkflowRunIds["exec-B"] == 2_000)
        #expect(rRunIdLessLink.retiredWorkflowToolUseIds["tu-rl"] == 2_000)
        rRunIdLessLink.apply(
            StreamEventPayload(
                eventType: "task_start", toolUseId: "tu-rl", taskId: "tu-rl", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "tu-rl", runId: "exec-D", summary: "D reclaim", status: "running", startTime: 5_500, toolUseId: "tu-rl")
            ),
            nowMs: 6_200
        )
        #expect(rRunIdLessLink.workflowRuns.contains(where: { $0.runId == "exec-D" && $0.status == "running" }))

        // Case 4b: Canonical A@5000 + live timestamp-less provisional B ingested via apply(nowMs: 6000)
        // (so enrichNew synthesizes startTime=6000 with isStartTimeSynthesized=true) + runId-less link@2000 ->
        // ignores synthesized 6000 for ordering, applies fallback bStart=2000 to B, keeps A@5000 active, retires B at 2000.
        var rNilProvStart = StreamTurnReducer()
        rNilProvStart.apply(
            StreamEventPayload(
                eventType: "task_start", taskId: "wf-np", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-np", runId: "exec-A", summary: "A canon", status: "running", startTime: 5_000)
            ),
            nowMs: 5_000
        )
        rNilProvStart.apply(
            StreamEventPayload(
                eventType: "task_start", toolUseId: "tu-np", taskId: "tu-np", taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(taskId: "tu-np", runId: "exec-B", summary: "B no ts", status: "running", startTime: nil, toolUseId: "tu-np")
            ),
            nowMs: 6_000
        )
        #expect(rNilProvStart.workflowRuns.first(where: { $0.runId == "exec-B" })?.isStartTimeSynthesized == true)
        rNilProvStart.applySnapshot(
            StreamSnapshotPayload(
                taskStates: [StreamSnapshotTaskState(
                    id: "wf-np", title: "Link 2000", status: "failed", taskType: "local_workflow",
                    workflowRun: WorkflowRunSnapshot(taskId: "wf-np", runId: nil, summary: "Link", status: "failed", startTime: 2_000, toolUseId: "tu-np")
                )]
            ),
            nowMs: 6_100
        )
        #expect(rNilProvStart.workflowRuns.count == 1)
        #expect(rNilProvStart.workflowRuns[0].runId == "exec-A")
        #expect(rNilProvStart.retiredWorkflowRunIds["exec-B"] == 2_000)

        // Case 4c: Canonical A@5000 + winning provisional B@6000 + runId-less link@2000 ->
        // promotes B and preserves B.startTime == 6000 through final merge so delayed C@4000 cannot supersede B.
        var rWinProvPreserve = StreamTurnReducer()
        rWinProvPreserve.workflowRuns = [
            WorkflowRunSnapshot(taskId: "wf-wp", runId: "exec-A", summary: "A old", status: "running", startTime: 5_000),
            WorkflowRunSnapshot(taskId: "tu-wp", runId: "exec-B", summary: "B newest", status: "running", startTime: 6_000, toolUseId: "tu-wp"),
        ]
        rWinProvPreserve.applySnapshot(
            StreamSnapshotPayload(
                taskStates: [StreamSnapshotTaskState(
                    id: "wf-wp", title: "Link 2000", status: "running", taskType: "local_workflow",
                    workflowRun: WorkflowRunSnapshot(taskId: "wf-wp", runId: nil, summary: "Link", status: "running", startTime: 2_000, toolUseId: "tu-wp")
                )]
            ),
            nowMs: 6_500
        )
        #expect(rWinProvPreserve.workflowRuns.count == 1)
        #expect(rWinProvPreserve.workflowRuns[0].runId == "exec-B")
        #expect(rWinProvPreserve.workflowRuns[0].startTime == 6_000)
        rWinProvPreserve.apply(
            StreamEventPayload(
                eventType: "task_notification", taskId: "wf-wp", taskStatus: "failed", summary: "Delayed C",
                workflowRun: WorkflowRunSnapshot(taskId: "wf-wp", runId: "exec-C", summary: "C old", status: "failed", startTime: 4_000)
            ),
            nowMs: 7_000
        )
        #expect(rWinProvPreserve.workflowRuns[0].runId == "exec-B")
        #expect(rWinProvPreserve.workflowRuns[0].status == "running")
    }
}
