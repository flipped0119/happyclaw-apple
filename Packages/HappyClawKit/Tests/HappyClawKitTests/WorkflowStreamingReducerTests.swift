import Foundation
import Testing
@testable import HappyClawKit

@Suite("Workflow Live Streaming · Models, WS Frames & Reducer")
struct WorkflowStreamingReducerTests {
    // MARK: - Model Backward-Compatible & Resilient Decoding

    @Test("SDKTaskUsage decodes camelCase, snake_case, and float numbers; rejects unrelated objects")
    func sdkTaskUsageDecoding() throws {
        let camel = try JSONDecoder().decode(
            SDKTaskUsage.self,
            from: Data(#"{"totalTokens":12500,"toolUses":14,"durationMs":8420}"#.utf8)
        )
        #expect(camel == SDKTaskUsage(totalTokens: 12_500, toolUses: 14, durationMs: 8_420))

        let snake = try JSONDecoder().decode(
            SDKTaskUsage.self,
            from: Data(#"{"total_tokens":3200.0,"tool_uses":5,"duration_ms":1500.5}"#.utf8)
        )
        #expect(snake == SDKTaskUsage(totalTokens: 3_200, toolUses: 5, durationMs: 1_500))

        let partial = try JSONDecoder().decode(
            SDKTaskUsage.self,
            from: Data(#"{"totalTokens":900}"#.utf8)
        )
        #expect(partial == SDKTaskUsage(totalTokens: 900, toolUses: 0, durationMs: 0))

        let roundTripped = try JSONDecoder().decode(SDKTaskUsage.self, from: try JSONEncoder().encode(camel))
        #expect(roundTripped == camel)

        let unrelated = try? JSONDecoder().decode(SDKTaskUsage.self, from: Data(#"{"foo":"bar"}"#.utf8))
        #expect(unrelated == nil)
    }

    @Test("StreamTaskPatch decodes snake_case and camelCase and degrades malformed fields to nil")
    func streamTaskPatchDecoding() throws {
        let snake = try JSONDecoder().decode(
            StreamTaskPatch.self,
            from: Data(#"{"status":"killed","description":"用户终止","end_time":1700001234000,"total_paused_ms":250,"error":"interrupted","is_backgrounded":true}"#.utf8)
        )
        #expect(snake.status == "killed")
        #expect(snake.description == "用户终止")
        #expect(snake.endTime == 1_700_001_234_000)
        #expect(snake.totalPausedMs == 250)
        #expect(snake.error == "interrupted")
        #expect(snake.isBackgrounded == true)

        let camel = try JSONDecoder().decode(
            StreamTaskPatch.self,
            from: Data(#"{"status":"completed","endTime":1700002000000,"totalPausedMs":0,"isBackgrounded":false}"#.utf8)
        )
        #expect(camel.status == "completed")
        #expect(camel.endTime == 1_700_002_000_000)
        #expect(camel.totalPausedMs == 0)
        #expect(camel.isBackgrounded == false)

        let malformedFields = try JSONDecoder().decode(
            StreamTaskPatch.self,
            from: Data(#"{"status":"failed","end_time":"not-a-number","total_paused_ms":"bad","is_backgrounded":"yes","error":"boom"}"#.utf8)
        )
        #expect(malformedFields.status == "failed")
        #expect(malformedFields.endTime == nil)
        #expect(malformedFields.totalPausedMs == nil)
        #expect(malformedFields.isBackgrounded == nil)
        #expect(malformedFields.error == "boom")

        let roundTripped = try JSONDecoder().decode(StreamTaskPatch.self, from: try JSONEncoder().encode(snake))
        #expect(roundTripped == snake)
    }

    @Test("WorkflowRunSnapshot and WorkflowAgentSnapshot stay backward-compatible across legacy and full payloads")
    func workflowSnapshotDecodingAndResilience() throws {
        // Legacy minimal payload (old server / cached SQLite row without new fields)
        let legacyJSON = Data(#"""
        {
          "taskId": "wf-legacy",
          "summary": "Legacy workflow",
          "status": "completed",
          "phases": [{ "index": 0, "title": "Scan" }],
          "agents": [{ "index": 0, "label": "scanner", "state": "done" }]
        }
        """#.utf8)
        let legacy = try JSONDecoder().decode(WorkflowRunSnapshot.self, from: legacyJSON)
        #expect(legacy.taskId == "wf-legacy")
        #expect(legacy.startTime == nil)
        #expect(legacy.completedAt == nil)
        #expect(legacy.error == nil)
        #expect(legacy.toolUseId == nil)
        #expect(legacy.agents.count == 1)
        #expect(legacy.agents[0].fallbackModel == nil)
        #expect(legacy.agents[0].attempt == nil)

        // Full new payload with snake_case fallbacks and one malformed agent entry
        let fullJSON = Data(#"""
        {
          "task_id": "wf-full",
          "run_id": "run-99",
          "workflow_name": "review-pr",
          "summary": "Reviewing 2 dimensions",
          "status": "running",
          "start_time": 1700000001000,
          "completed_at": 1700000009000,
          "duration_ms": 8000,
          "agent_count": 2,
          "total_tokens": 9500,
          "total_tool_calls": 11,
          "error": "none",
          "tool_use_id": "tu-wf-1",
          "phases": [
            { "index": 0, "title": "Review", "detail": "parallel dimensions" },
            "corrupted-phase-ignored"
          ],
          "agents": [
            {
              "index": 0,
              "label": "review:bugs",
              "phase_index": 0,
              "phase_title": "Review",
              "agent_id": "ag-1",
              "model": "claude-opus-4-6",
              "fallback_model": "claude-sonnet-4-6",
              "state": "running",
              "queued_at": 1700000001100,
              "started_at": 1700000001200,
              "completed_at": 1700000005000,
              "attempt": 2,
              "last_tool_name": "Grep",
              "last_tool_summary": "searching reducers",
              "prompt_preview": "Check reducer edge cases",
              "result_preview": "Found 0 blockers",
              "tokens": 4100,
              "tool_calls": 6,
              "duration_ms": 3800
            },
            12345
          ]
        }
        """#.utf8)
        let full = try JSONDecoder().decode(WorkflowRunSnapshot.self, from: fullJSON)
        #expect(full.taskId == "wf-full")
        #expect(full.runId == "run-99")
        #expect(full.workflowName == "review-pr")
        #expect(full.startTime == 1_700_000_001_000)
        #expect(full.completedAt == 1_700_000_009_000)
        #expect(full.durationMs == 8_000)
        #expect(full.agentCount == 2)
        #expect(full.totalTokens == 9_500)
        #expect(full.totalToolCalls == 11)
        #expect(full.error == "none")
        #expect(full.toolUseId == "tu-wf-1")
        #expect(full.phases.count == 1)
        #expect(full.phases[0].title == "Review")
        #expect(full.agents.count == 1)
        let agent = full.agents[0]
        #expect(agent.fallbackModel == "claude-sonnet-4-6")
        #expect(agent.queuedAt == 1_700_000_001_100)
        #expect(agent.startedAt == 1_700_000_001_200)
        #expect(agent.completedAt == 1_700_000_005_000)
        #expect(agent.attempt == 2)
        #expect(agent.promptPreview == "Check reducer edge cases")
        #expect(agent.toolCalls == 6)

        let roundTripped = try JSONDecoder().decode(WorkflowRunSnapshot.self, from: try JSONEncoder().encode(full))
        #expect(roundTripped == full)
    }

    @Test("StreamSnapshotTaskState decodes full, minimal, snake_case, and malformed sub-fields gracefully")
    func snapshotTaskStateDecoding() throws {
        let fullJSON = Data(#"""
        {
          "id": "task-wf-1",
          "title": "Audit PR",
          "status": "running",
          "subagent_type": "workflow",
          "task_type": "local_workflow",
          "workflow_name": "audit-pr",
          "workflow_run": { "taskId": "task-wf-1", "summary": "Phase 1", "status": "running" },
          "sdk_task_usage": { "total_tokens": 2100, "tool_uses": 3, "duration_ms": 950 },
          "latest_summary": "Scanning files",
          "last_tool_name": "Grep",
          "updated_at": 1700000100000
        }
        """#.utf8)
        let full = try JSONDecoder().decode(StreamSnapshotTaskState.self, from: fullJSON)
        #expect(full.id == "task-wf-1")
        #expect(full.taskType == "local_workflow")
        #expect(full.workflowName == "audit-pr")
        #expect(full.workflowRun?.taskId == "task-wf-1")
        #expect(full.usage == SDKTaskUsage(totalTokens: 2_100, toolUses: 3, durationMs: 950))
        #expect(full.latestSummary == "Scanning files")
        #expect(full.lastToolName == "Grep")
        #expect(full.updatedAt == 1_700_000_100_000)
        #expect(full.isWorkflowTask == true)

        // Malformed optional sub-fields must degrade to nil without failing the task state
        let degradedJSON = Data(#"""
        {
          "id": "task-sub-1",
          "title": "Plain subagent",
          "status": "running",
          "taskType": "subagent",
          "workflowRun": "not-an-object",
          "usage": { "unrelated": true },
          "updatedAt": "invalid"
        }
        """#.utf8)
        let degraded = try JSONDecoder().decode(StreamSnapshotTaskState.self, from: degradedJSON)
        #expect(degraded.id == "task-sub-1")
        #expect(degraded.workflowRun == nil)
        #expect(degraded.usage == nil)
        #expect(degraded.updatedAt == nil)
        #expect(degraded.isWorkflowTask == false)

        // Missing id with no workflowRun fails cleanly
        let missingId = try? JSONDecoder().decode(StreamSnapshotTaskState.self, from: Data(#"{"title":"No id"}"#.utf8))
        #expect(missingId == nil)
    }

    // MARK: - WebSocket Frame Parsing

    @Test("HappyClawWebSocketClient parses stream_event workflow fields and degrades malformed sub-fields")
    func parsesWorkflowStreamEventFrames() throws {
        let camelFrame = #"""
        {
          "type": "stream_event",
          "chatJid": "web:main",
          "agentId": "sess-1",
          "runId": "turn-run-1",
          "event": {
            "eventType": "task_progress",
            "taskId": "wf-1",
            "toolUseId": "tu-wf-1",
            "taskType": "local_workflow",
            "workflowName": "review-changes",
            "lastToolName": "Read",
            "summary": "Running 2 verifiers",
            "sdkTaskUsage": { "totalTokens": 4800, "toolUses": 9, "durationMs": 2300 },
            "taskPatch": { "status": "running", "description": "Verifying", "is_backgrounded": true },
            "workflowRun": {
              "taskId": "wf-1",
              "runId": "wf-run-7",
              "workflowName": "review-changes",
              "summary": "Running 2 verifiers",
              "status": "running",
              "startTime": 1700000000000,
              "phases": [{ "index": 0, "title": "Review" }, { "index": 1, "title": "Verify" }],
              "agents": [{ "index": 0, "label": "review:bugs", "state": "done", "tokens": 2400 }]
            }
          }
        }
        """#

        guard case let .streamEvent(chatJid, payload) = HappyClawWebSocketClient.parseFrame(camelFrame) else {
            Issue.record("Expected .streamEvent")
            return
        }
        #expect(chatJid == "web:main#agent:sess-1")
        #expect(payload.eventType == "task_progress")
        #expect(payload.taskType == "local_workflow")
        #expect(payload.workflowName == "review-changes")
        #expect(payload.lastToolName == "Read")
        #expect(payload.sdkTaskUsage == SDKTaskUsage(totalTokens: 4_800, toolUses: 9, durationMs: 2_300))
        #expect(payload.taskPatch?.isBackgrounded == true)
        #expect(payload.workflowRun?.runId == "wf-run-7")
        #expect(payload.workflowRun?.phases.count == 2)
        #expect(payload.workflowRun?.agents.count == 1)

        // Snake_case keys and malformed sub-field must NEVER drop the frame
        let resilientFrame = #"""
        {
          "type": "stream_event",
          "chatJid": "web:main#agent:sess-1",
          "event": {
            "eventType": "task_updated",
            "task_id": "wf-2",
            "task_type": "local_workflow",
            "workflow_name": "migrate-api",
            "last_tool_name": "Edit",
            "workflow_run": "corrupted",
            "sdk_task_usage": { "bad": "shape" },
            "task_patch": { "status": "failed", "error": "timeout", "end_time": 1700000500000 }
          }
        }
        """#

        guard case let .streamEvent(_, resilientPayload) = HappyClawWebSocketClient.parseFrame(resilientFrame) else {
            Issue.record("Malformed sub-fields must not drop stream_event frame")
            return
        }
        #expect(resilientPayload.taskId == "wf-2")
        #expect(resilientPayload.taskType == "local_workflow")
        #expect(resilientPayload.workflowName == "migrate-api")
        #expect(resilientPayload.lastToolName == "Edit")
        #expect(resilientPayload.workflowRun == nil)
        #expect(resilientPayload.sdkTaskUsage == nil)
        #expect(resilientPayload.taskPatch?.status == "failed")
        #expect(resilientPayload.taskPatch?.error == "timeout")
        #expect(resilientPayload.taskPatch?.endTime == 1_700_000_500_000)
    }

    @Test("HappyClawWebSocketClient parses stream_snapshot.taskStates with deterministic order and bad-entry tolerance")
    func parsesStreamSnapshotTaskStates() {
        let snapshotFrame = #"""
        {
          "type": "stream_snapshot",
          "chatJid": "web:main",
          "agentId": "sess-1",
          "runId": "run-1",
          "snapshot": {
            "partialText": "正在分析",
            "thinkingText": "",
            "isThinking": false,
            "taskStates": {
              "wf-later": {
                "title": "Second Workflow",
                "status": "running",
                "taskType": "local_workflow",
                "workflowName": "second-wf",
                "updatedAt": 2000,
                "workflowRun": {
                  "taskId": "wf-later",
                  "summary": "Phase 2",
                  "status": "running",
                  "startTime": 2000,
                  "phases": [{ "index": 0, "title": "Build" }],
                  "agents": []
                }
              },
              "wf-earlier": {
                "title": "First Workflow",
                "status": "completed",
                "taskType": "local_workflow",
                "workflowName": "first-wf",
                "updatedAt": 1000,
                "workflowRun": {
                  "taskId": "wf-earlier",
                  "summary": "Done",
                  "status": "completed",
                  "startTime": 1000,
                  "phases": [{ "index": 0, "title": "Scan" }],
                  "agents": [{ "index": 0, "label": "scan:1", "state": "done" }]
                }
              },
              "bad-entry": "not-a-dictionary"
            }
          }
        }
        """#

        final class CapturedWarnings: @unchecked Sendable {
            private let lock = NSLock()
            private var titles: [String] = []
            func append(_ title: String) { lock.withLock { titles.append(title) } }
            func snapshot() -> [String] { lock.withLock { titles } }
        }
        let warnings = CapturedWarnings()

        let event = HCDiagnosticSink.withScopedHandler({ diag in
            warnings.append(diag.title)
        }) {
            HappyClawWebSocketClient.parseFrame(snapshotFrame)
        }

        guard case let .streamSnapshot(chatJid, runId, snapshot) = event else {
            Issue.record("Expected .streamSnapshot")
            return
        }
        #expect(chatJid == "web:main#agent:sess-1")
        #expect(runId == "run-1")
        #expect(snapshot.taskStates?.count == 2)
        // Sorted deterministically by startTime ascending, and inner id backfilled from dictionary key
        #expect(snapshot.taskStates?[0].id == "wf-earlier")
        #expect(snapshot.taskStates?[1].id == "wf-later")
        #expect(warnings.snapshot().contains { $0.contains("taskStates") })

        // Snake_case task_states fallback
        let snakeSnapshotFrame = #"""
        {
          "type": "stream_snapshot",
          "chatJid": "web:main#agent:sess-1",
          "snapshot": {
            "partialText": "",
            "thinkingText": "",
            "task_states": {
              "wf-snake": {
                "id": "wf-snake",
                "title": "Snake Workflow",
                "status": "running",
                "task_type": "local_workflow"
              }
            }
          }
        }
        """#
        guard case let .streamSnapshot(_, _, snakeSnap) = HappyClawWebSocketClient.parseFrame(snakeSnapshotFrame) else {
            Issue.record("Expected snake_case .streamSnapshot")
            return
        }
        #expect(snakeSnap.taskStates?.count == 1)
        #expect(snakeSnap.taskStates?.first?.id == "wf-snake")

        // Legacy snapshot omitting taskStates keeps nil
        let legacyFrame = #"""
        {
          "type": "stream_snapshot",
          "chatJid": "web:main#agent:sess-1",
          "snapshot": { "partialText": "hi", "thinkingText": "" }
        }
        """#
        guard case let .streamSnapshot(_, _, legacySnap) = HappyClawWebSocketClient.parseFrame(legacyFrame) else {
            Issue.record("Expected legacy .streamSnapshot")
            return
        }
        #expect(legacySnap.taskStates == nil)
    }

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
