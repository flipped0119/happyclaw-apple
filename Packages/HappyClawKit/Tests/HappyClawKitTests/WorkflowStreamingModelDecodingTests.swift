import Foundation
import Testing
@testable import HappyClawKit

@Suite("Workflow Live Streaming · Models & WS Frames")
struct WorkflowStreamingModelDecodingTests {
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

    @Test("stream_snapshot.taskStates sorts mixed epoch-second and epoch-millisecond timestamps chronologically")
    func mixedUnitTaskStatesOrder() {
        let frame = #"""
        {
          "type": "stream_snapshot",
          "chatJid": "web:main#agent:sess-1",
          "snapshot": {
            "partialText": "",
            "thinkingText": "",
            "taskStates": {
              "wf-later-sec": {
                "title": "Later in seconds",
                "status": "running",
                "taskType": "local_workflow",
                "workflowRun": {
                  "taskId": "wf-later-sec",
                  "summary": "Later",
                  "status": "running",
                  "startTime": 1760000100
                }
              },
              "wf-earlier-ms": {
                "title": "Earlier in milliseconds",
                "status": "running",
                "taskType": "local_workflow",
                "workflowRun": {
                  "taskId": "wf-earlier-ms",
                  "summary": "Earlier",
                  "status": "running",
                  "startTime": 1760000050000
                }
              }
            }
          }
        }
        """#
        guard case let .streamSnapshot(_, _, snap) = HappyClawWebSocketClient.parseFrame(frame) else {
            Issue.record("Expected .streamSnapshot")
            return
        }
        #expect(snap.taskStates?.map(\.id) == ["wf-earlier-ms", "wf-later-sec"])
    }

    @Test("Fully snake_case nested stream_event decodes parent_tool_use_id/is_nested and is blocked from main reply")
    func snakeCaseNestedTextDeltaBlockedFromMainReply() {
        let frame = #"""
        {
          "type": "stream_event",
          "chatJid": "web:main#agent:sess-1",
          "run_id": "run-snake-1",
          "event": {
            "event_type": "text_delta",
            "text": "subagent leaked output",
            "parent_tool_use_id": "toolu_parent_1",
            "is_nested": true
          }
        }
        """#
        guard case let .streamEvent(_, payload) = HappyClawWebSocketClient.parseFrame(frame) else {
            Issue.record("Expected .streamEvent")
            return
        }
        #expect(payload.eventType == "text_delta")
        #expect(payload.parentToolUseId == "toolu_parent_1")
        #expect(payload.isNested == true)
        #expect(payload.runId == "run-snake-1")

        var reducer = StreamTurnReducer()
        reducer.start(startedAt: Date(timeIntervalSince1970: 1))
        reducer.apply(payload, nowMs: 1_500)
        #expect(reducer.partialText.isEmpty)
    }

    @Test("Sparse JSON agent update omitting index preserves existing nonzero agent index")
    func sparseJsonAgentUpdatePreservesNonzeroIndex() throws {
        var reducer = StreamTurnReducer()
        reducer.apply(
            StreamEventPayload(
                eventType: "task_start",
                taskId: "wf-idx",
                taskType: "local_workflow",
                workflowRun: WorkflowRunSnapshot(
                    taskId: "wf-idx",
                    summary: "Running",
                    status: "running",
                    agents: [
                        WorkflowAgentSnapshot(index: 3, label: "worker-3", agentId: "ag-3", state: "running"),
                    ]
                )
            ),
            nowMs: 1_000
        )
        let sparseUpdate = try JSONDecoder().decode(
            WorkflowRunSnapshot.self,
            from: Data(#"""
            {
              "taskId": "wf-idx",
              "summary": "Updated",
              "status": "running",
              "agents": [{ "agentId": "ag-3", "state": "done", "resultPreview": "ok" }]
            }
            """#.utf8)
        )
        reducer.apply(
            StreamEventPayload(eventType: "task_progress", taskId: "wf-idx", workflowRun: sparseUpdate),
            nowMs: 2_000
        )
        #expect(reducer.workflowRuns.first?.agents.count == 1)
        #expect(reducer.workflowRuns.first?.agents.first?.index == 3)
        #expect(reducer.workflowRuns.first?.agents.first?.label == "worker-3")
        #expect(reducer.workflowRuns.first?.agents.first?.state == "done")
    }

    @Test("Live stream_event backfills missing nested workflowRun.taskId from outer taskId before decoding")
    func backfillsMissingNestedWorkflowRunTaskId() {
        let frame = #"""
        {
          "type": "stream_event",
          "chatJid": "web:main#agent:sess-1",
          "event": {
            "eventType": "task_progress",
            "taskId": "wf-outer-42",
            "taskType": "local_workflow",
            "workflowRun": {
              "workflowName": "outer-backfill",
              "summary": "Running agents",
              "status": "running",
              "agents": [{ "index": 0, "label": "worker", "state": "running" }]
            }
          }
        }
        """#
        guard case let .streamEvent(_, payload) = HappyClawWebSocketClient.parseFrame(frame) else {
            Issue.record("Expected .streamEvent")
            return
        }
        #expect(payload.workflowRun?.taskId == "wf-outer-42")
        #expect(payload.workflowRun?.agents.count == 1)

        // Array-form stream_snapshot.taskStates also backfills missing nested workflowRun.taskId
        let arraySnapshot = #"""
        {
          "type": "stream_snapshot",
          "chatJid": "web:main#agent:sess-1",
          "snapshot": {
            "partialText": "",
            "thinkingText": "",
            "taskStates": [
              {
                "id": "wf-arr-7",
                "title": "Array WF",
                "status": "running",
                "workflowRun": { "summary": "Audit", "status": "running" }
              }
            ]
          }
        }
        """#
        guard case let .streamSnapshot(_, _, snap) = HappyClawWebSocketClient.parseFrame(arraySnapshot) else {
            Issue.record("Expected array .streamSnapshot")
            return
        }
        #expect(snap.taskStates?.first?.workflowRun?.taskId == "wf-arr-7")

        // Snake_case run_id on stream_snapshot is decoded so stale-run fencing rejects mismatched snapshots
        let snakeRunSnapshot = #"""
        {
          "type": "stream_snapshot",
          "chatJid": "web:main#agent:sess-1",
          "run_id": "run-old-A",
          "snapshot": { "partialText": "", "thinkingText": "" }
        }
        """#
        guard case let .streamSnapshot(_, decodedRunId, _) = HappyClawWebSocketClient.parseFrame(snakeRunSnapshot) else {
            Issue.record("Expected snake run_id .streamSnapshot")
            return
        }
        #expect(decodedRunId == "run-old-A")
    }
}
