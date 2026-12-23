import Foundation
import Testing
@testable import HappyClawKit

@Suite("StreamTurnReducer")
struct StreamStepsTests {
    @Test("Reduces thinking, tool calls, and text deltas in chronological order")
    func reducesFullTurn() {
        var reducer = StreamTurnReducer()
        reducer.start()

        reducer.apply(StreamEventPayload(eventType: "thinking_start"), nowMs: 1000)
        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "**检查鉴权中间件**\n先读取 auth.ts"), nowMs: 1100)
        reducer.apply(StreamEventPayload(eventType: "thinking_end", thinkingDurationMs: 420), nowMs: 1420)

        reducer.apply(
            StreamEventPayload(
                eventType: "tool_use_start",
                toolUseId: "call_1",
                toolName: "Read",
                toolInputSummary: "src/middleware/auth.ts"
            ),
            nowMs: 1500
        )
        reducer.apply(
            StreamEventPayload(
                eventType: "tool_result",
                toolUseId: "call_1",
                toolResultPreview: "170 lines read",
                isError: false
            ),
            nowMs: 1700
        )

        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "已完成 "), nowMs: 1800)
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "Bearer 认证改造。"), nowMs: 1900)
        reducer.finish(at: 2000)

        #expect(reducer.partialText == "已完成 Bearer 认证改造。")
        #expect(reducer.isStreaming == false)
        #expect(reducer.steps.count == 2)
        #expect(reducer.steps[0].kind == .thinking)
        #expect(reducer.steps[0].title == "检查鉴权中间件")
        #expect(reducer.steps[0].durationMs == 420)
        #expect(reducer.steps[1].kind == .tool)
        #expect(reducer.steps[1].toolName == "Read")
        #expect(reducer.steps[1].status == .done)
        #expect(reducer.steps[1].resultPreview == "170 lines read")
    }

    @Test("Handles subagent tasks, commentary progress, tool errors, and reset")
    func handlesTasksErrorsAndReset() {
        var reducer = StreamTurnReducer()
        reducer.apply(
            StreamEventPayload(eventType: "commentary", text: "正在扫描仓库", progress: true),
            nowMs: 100
        )
        reducer.apply(
            StreamEventPayload(eventType: "task_start", taskId: "t1", taskDescription: "运行测试"),
            nowMs: 200
        )
        reducer.apply(
            StreamEventPayload(eventType: "task_progress", taskId: "t1", summary: "执行中 50%"),
            nowMs: 300
        )
        reducer.apply(
            StreamEventPayload(eventType: "task_notification", taskId: "t1", taskStatus: "failed", summary: "退出码 1"),
            nowMs: 400
        )
        reducer.apply(
            StreamEventPayload(eventType: "tool_use_start", toolUseId: "b1", toolName: "Bash"),
            nowMs: 500
        )
        reducer.apply(
            StreamEventPayload(eventType: "tool_result", toolUseId: "b1", toolResultPreview: "Permission denied", isError: true),
            nowMs: 600
        )

        #expect(reducer.steps.count == 3)
        #expect(reducer.steps[0].kind == .text)
        #expect(reducer.steps[0].progress == true)
        #expect(reducer.steps[1].kind == .task)
        #expect(reducer.steps[1].status == .error)
        #expect(reducer.steps[1].summary == "退出码 1")
        #expect(reducer.steps[2].kind == .tool)
        #expect(reducer.steps[2].status == .error)

        reducer.reset()
        #expect(reducer.steps.isEmpty)
        #expect(reducer.partialText.isEmpty)
        #expect(reducer.isStreaming == false)
    }

    @Test("Parses AskUserQuestion frames from WebSocket JSON")
    func parsesAskUserQuestionFrame() {
        let json = """
        {
          "type": "stream_event",
          "chatJid": "web:main#agent:s1",
          "event": {
            "eventType": "tool_use_start",
            "toolUseId": "q_1",
            "toolName": "AskUserQuestion",
            "toolInput": {
              "questions": [
                {
                  "question": "选择部署策略？",
                  "options": [
                    { "label": "独立仓库", "description": "推荐，与主仓解耦" },
                    { "label": "放进 fork", "description": "同仓维护" }
                  ]
                }
              ]
            }
          }
        }
        """

        let parsed = HappyClawWebSocketClient.parseFrame(json)
        guard case let .streamEvent(chatJid, payload) = parsed else {
            Issue.record("Expected streamEvent")
            return
        }
        #expect(chatJid == "web:main#agent:s1")
        #expect(payload.questions?.count == 1)
        #expect(payload.questions?.first?.question == "选择部署策略？")
        #expect(payload.questions?.first?.options == ["独立仓库", "放进 fork"])
    }

    @Test("Isolates nested subagent events so main thinking never flickers or gets cleared")
    func isolatesNestedSubagentThinking() {
        var reducer = StreamTurnReducer()
        reducer.start(startedAt: Date(timeIntervalSince1970: 1))

        reducer.apply(StreamEventPayload(eventType: "thinking_start"), nowMs: 1000)
        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "**主任务分析**\n检查根因"), nowMs: 1100)
        // Nested subagent starts/ends thinking or emits text — must NOT corrupt top-level thinking or partialText
        reducer.apply(StreamEventPayload(eventType: "thinking_start", parentToolUseId: "sub_1", isNested: true), nowMs: 1200)
        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "子任务内部思考", parentToolUseId: "sub_1", isNested: true), nowMs: 1250)
        reducer.apply(StreamEventPayload(eventType: "thinking_end", thinkingDurationMs: 50, parentToolUseId: "sub_1", isNested: true), nowMs: 1260)
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "子任务输出不应混入主回复", parentToolUseId: "sub_1", isNested: true), nowMs: 1300)

        #expect(reducer.isThinkingActive == true)
        #expect(reducer.partialText.isEmpty)
        #expect(reducer.combinedThinkingText.contains("主任务分析"))
        #expect(!reducer.combinedThinkingText.contains("子任务内部思考"))
        #expect(reducer.latestThinkingTitle == "主任务分析")
        #expect(reducer.phaseLabel == "思考中")

        reducer.apply(StreamEventPayload(eventType: "thinking_end", thinkingDurationMs: 500), nowMs: 1500)
        #expect(reducer.isThinkingActive == false)
        #expect(reducer.totalThinkingDurationMs == 500)
    }

    @Test("applySnapshot hydrates active thinking, partial text, and active tools idempotently")
    func hydratesFromStreamSnapshot() {
        var reducer = StreamTurnReducer()
        let snapshot = StreamSnapshotPayload(
            partialText: "已定位到问题：",
            thinkingText: "**排查丢消息**\n核对 WS 路由",
            thinkingDurationMs: 1800,
            thinkingStartedAt: nil,
            isThinking: true,
            awaitingModel: false,
            activeTools: [
                StreamSnapshotActiveTool(toolUseId: "tool-1", toolName: "Grep", skillName: nil, toolInputSummary: "new_message", isNested: false)
            ],
            systemStatus: nil,
            turnId: "turn-snap-1",
            progress: ["检索关键代码"]
        )
        reducer.applySnapshot(snapshot, nowMs: 2000)

        #expect(reducer.isStreaming == true)
        #expect(reducer.partialText == "已定位到问题：")
        #expect(reducer.combinedThinkingText.contains("排查丢消息"))
        #expect(reducer.steps.contains(where: { $0.kind == .tool && $0.toolName == "Grep" }))
        #expect(reducer.steps.contains(where: { $0.kind == .text && $0.text == "检索关键代码" }))

        // Applying a second snapshot with empty partialText must not wipe already accumulated text
        let sparseSnapshot = StreamSnapshotPayload(partialText: "", thinkingText: "", isThinking: false)
        reducer.applySnapshot(sparseSnapshot, nowMs: 2500)
        #expect(reducer.partialText == "已定位到问题：")
    }

    @Test("status:interrupted freezes partial output and blocks late deltas until next run")
    func interruptedStatusFreezesTurnAndIgnoresLateDeltas() {
        var reducer = StreamTurnReducer()
        reducer.start(startedAt: Date(timeIntervalSince1970: 100))
        reducer.apply(StreamEventPayload(eventType: "thinking_start"), nowMs: 100_000)
        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "分析代码"), nowMs: 100_500)
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "部分输出"), nowMs: 101_000)
        reducer.apply(StreamEventPayload(eventType: "tool_use_start", toolUseId: "t1", toolName: "Bash"), nowMs: 101_500)

        reducer.apply(StreamEventPayload(eventType: "status", statusText: "interrupted"), nowMs: 102_000)

        #expect(reducer.isStreaming == false)
        #expect(reducer.isInterrupted == true)
        #expect(reducer.isActivelyRunning == false)
        #expect(reducer.shouldDisplayLiveTurn == true)
        #expect(reducer.phaseLabel == "已停止")
        #expect(reducer.partialText == "部分输出")
        #expect(reducer.interruptedAt == Date(timeIntervalSince1970: 102))
        #expect(reducer.steps.allSatisfy { $0.status != .running })

        // Late-arriving deltas must not mutate a frozen interrupted turn
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "迟到文本"), nowMs: 103_000)
        #expect(reducer.partialText == "部分输出")
        #expect(reducer.isStreaming == false)
        #expect(reducer.isInterrupted == true)

        // Starting a fresh turn clears interrupted state
        reducer.reset()
        reducer.start(startedAt: Date(timeIntervalSince1970: 110))
        #expect(reducer.isInterrupted == false)
        #expect(reducer.isActivelyRunning == true)
    }

    @Test("applySnapshot with interrupted systemStatus hydrates as frozen")
    func snapshotInterruptedHydratesFrozen() {
        var reducer = StreamTurnReducer()
        let snapshot = StreamSnapshotPayload(
            partialText: "已被中断的内容",
            thinkingText: "",
            isThinking: false,
            systemStatus: "interrupted"
        )
        reducer.applySnapshot(snapshot, nowMs: 5000)
        #expect(reducer.isInterrupted == true)
        #expect(reducer.isStreaming == false)
        #expect(reducer.shouldDisplayLiveTurn == true)
        #expect(reducer.phaseLabel == "已停止")
        #expect(reducer.partialText == "已被中断的内容")
    }

    @Test("ChatMessage decodes finalization_reason and maps __system__ markers")
    func systemMessageAndFinalizationReasonDecoding() throws {
        let interruptMarker = ChatMessage(
            id: "sys-1",
            chatJid: "web:main#agent:s1",
            sender: "__system__",
            senderName: "system",
            content: "query_interrupted",
            timestamp: "2026-12-06T00:00:00Z",
            isFromMe: true
        )
        #expect(interruptMarker.isSystemMessage == true)
        #expect(interruptMarker.systemMessagePresentation == .init(style: .divider, text: "已停止"))

        let errorMarker = ChatMessage(
            id: "sys-2",
            chatJid: "web:main#agent:s1",
            sender: "__system__",
            senderName: "system",
            content: "agent_error:模型配额不足",
            timestamp: "2026-12-06T00:00:01Z",
            isFromMe: true
        )
        #expect(errorMarker.systemMessagePresentation == .init(style: .error, text: "模型配额不足"))

        let partialJSON = Data(#"""
        {
          "id": "msg-p1",
          "chat_jid": "web:main#agent:s1",
          "sender": "assistant",
          "sender_name": "HappyClaw",
          "content": "说到一半",
          "timestamp": "2026-12-06T00:00:02Z",
          "is_from_me": true,
          "source_kind": "interrupt_partial",
          "finalization_reason": "interrupted"
        }
        """#.utf8)
        let decoded = try JSONDecoder().decode(ChatMessage.self, from: partialJSON)
        #expect(decoded.isSystemMessage == false)
        #expect(decoded.finalizationReason == "interrupted")
        #expect(decoded.isInterruptedPartial == true)
    }

    @Test("StreamingStep decodes snake_case fields, kind/status aliases, object tool_input, and deterministic fallback IDs")
    func resilientStepKindStatusAndSnakeCaseDecoding() throws {
        let json = """
        [
          { "kind": "thought", "status": "in_progress", "text": "思考中" },
          { "kind": "function_call", "status": "failed", "tool_name": "Bash", "tool_input": { "cmd": "ls" }, "tool_use_id": "tu-1", "is_error": true },
          { "kind": "subagent", "status": "completed", "task_id": "t-1", "task_description": "调研", "duration_ms": 950.4 },
          { "kind": "commentary", "status": "future_state", "text": "阶段进展" },
          { "kind": "future_tool_event", "tool_name": "Grep", "status": "queued_remote" },
          { "kind": "future_subagent_event", "task_id": "sub-99" },
          { "kind": "future_unknown_kind", "text": "未知文本步骤" }
        ]
        """
        let decoded1 = try JSONDecoder().decode([StreamingStep].self, from: Data(json.utf8))
        let decoded2 = try JSONDecoder().decode([StreamingStep].self, from: Data(json.utf8))
        #expect(decoded1.count == 7)
        #expect(decoded1[0].kind == .thinking)
        #expect(decoded1[0].status == .running)
        #expect(decoded1[0].id == decoded2[0].id)
        #expect(decoded1[1].kind == .tool)
        #expect(decoded1[1].status == .error)
        #expect(decoded1[1].toolName == "Bash")
        #expect(decoded1[1].toolInput?.contains("ls") == true)
        #expect(decoded1[1].toolUseId == "tu-1")
        #expect(decoded1[2].kind == .task)
        #expect(decoded1[2].status == .done)
        #expect(decoded1[2].taskId == "t-1")
        #expect(decoded1[2].durationMs == 950)
        #expect(decoded1[3].kind == .text)
        #expect(decoded1[3].status == .unknown)
        #expect(decoded1[3].status != .done)
        #expect(decoded1[3].status != .error)
        #expect(decoded1[3].status != .running)
        // Unknown kind with tool/task metadata infers `.tool`/`.task`; bare unknown kind falls back to `.text`.
        #expect(decoded1[4].kind == .tool)
        #expect(decoded1[4].status == .unknown)
        #expect(decoded1[5].kind == .task)
        #expect(decoded1[6].kind == .text)

        // Interrupting a turn settles `.unknown` steps alongside `.running` steps so none stay stuck pending:
        // text steps finish `.done`; tool/task steps end `.error` with `.stopped` outcome matching the server.
        var reducer = StreamTurnReducer()
        reducer.steps = [decoded1[3], decoded1[4]]
        reducer.freezeForInterrupt(at: 5000)
        #expect(reducer.steps[0].status == .done)
        #expect(reducer.steps[1].status == .error)
        #expect(reducer.steps[1].outcome == .stopped)
        #expect(reducer.steps[1].resultPreview == "已停止")
    }

    @Test("StepOutcome, StepResultFacts round-trip, permission_denied, and stopped task notifications")
    func stepOutcomeFactsAndPermissionDenied() throws {
        // Unknown outcome decodes safely to .unknown for forward compatibility.
        let unknownOutcome = try JSONDecoder().decode(StepOutcome.self, from: Data(#""future_outcome""#.utf8))
        #expect(unknownOutcome == .unknown)

        // StepResultFacts preserves typed fields and unknown extra keys flat across round-trips.
        let factsJSON = Data(#"{"exitCode":0,"lines":12,"added":4,"removed":2,"truncated":true,"customMetric":"fast"}"#.utf8)
        let facts = try JSONDecoder().decode(StepResultFacts.self, from: factsJSON)
        #expect(facts.exitCode == 0)
        #expect(facts.lines == 12)
        #expect(facts.added == 4)
        #expect(facts.removed == 2)
        #expect(facts.truncated == true)
        #expect(facts.extra["customMetric"] == .string("fast"))
        #expect(facts.formattedSummary == "退出码 0 · 12 行 · +4 -2 · 已截断")
        let roundTripped = try JSONDecoder().decode(StepResultFacts.self, from: try JSONEncoder().encode(facts))
        #expect(roundTripped == facts)

        // Live reducer handles permission_denied (both updating an open tool and standalone),
        // task_notification(stopped) vs failed, toolResultFacts, and ignores nested permission_denied.
        var reducer = StreamTurnReducer()
        reducer.apply(StreamEventPayload(eventType: "tool_use_start", toolUseId: "tu-1", toolName: "Bash"), nowMs: 100)
        reducer.apply(
            StreamEventPayload(
                eventType: "tool_result",
                toolUseId: "tu-1",
                toolResultPreview: "ok",
                resultFacts: StepResultFacts(exitCode: 0, lines: 1),
                isError: false
            ),
            nowMs: 200
        )
        reducer.apply(
            StreamEventPayload(
                eventType: "permission_denied",
                toolUseId: "tu-standalone",
                toolName: "Write",
                permissionDeniedReason: "只读目录"
            ),
            nowMs: 300
        )
        reducer.apply(
            StreamEventPayload(
                eventType: "permission_denied",
                toolUseId: "tu-nested",
                toolName: "Write",
                permissionDeniedReason: "子代理忽略",
                parentToolUseId: "task-parent",
                isNested: true
            ),
            nowMs: 350
        )
        reducer.apply(StreamEventPayload(eventType: "task_start", taskId: "task-1", taskDescription: "跑单测"), nowMs: 400)
        reducer.apply(
            StreamEventPayload(eventType: "task_notification", taskId: "task-1", taskStatus: "stopped", summary: "已中断"),
            nowMs: 500
        )

        #expect(reducer.steps.count == 3)
        #expect(reducer.steps[0].resultFacts?.exitCode == 0)
        #expect(reducer.steps[1].toolUseId == "tu-standalone")
        #expect(reducer.steps[1].status == .error)
        #expect(reducer.steps[1].outcome == .denied)
        #expect(reducer.steps[1].resultPreview == "只读目录")
        #expect(reducer.steps[2].status == .error)
        #expect(reducer.steps[2].outcome == .stopped)
    }

    @Test("applySnapshot preserves repeated identical progress lines within one turn while remaining idempotent")
    func applySnapshotRepeatedProgressMultisetDedup() {
        var reducer = StreamTurnReducer()
        reducer.apply(StreamEventPayload(eventType: "commentary", text: "检查构建日志", progress: true), nowMs: 100)
        let snapshot = StreamSnapshotPayload(progress: ["检查构建日志", "重新执行测试", "检查构建日志"])

        reducer.applySnapshot(snapshot, nowMs: 200)
        let texts = reducer.steps.filter { $0.kind == .text }.compactMap(\.text)
        #expect(texts == ["检查构建日志", "重新执行测试", "检查构建日志"])

        // Applying the same snapshot again is idempotent (no further duplicates).
        reducer.applySnapshot(snapshot, nowMs: 300)
        let textsAfterRepeat = reducer.steps.filter { $0.kind == .text }.compactMap(\.text)
        #expect(textsAfterRepeat == ["检查构建日志", "重新执行测试", "检查构建日志"])
    }

    @Test("TurnTraceData trace fallback uses turn timestamp / createdAt instead of 1970 index")
    func turnTraceFallbackTimestampUsesTurnStart() throws {
        let json = Data(#"""
        {
          "turn_id": "turn-ts-fallback",
          "created_at": "2026-12-01T10:00:00.000Z",
          "trace": [
            { "id": "rec-1", "kind": "tool", "tool_name": "Bash", "summary": "first" },
            { "id": "rec-2", "kind": "tool", "tool_name": "Read", "summary": "second" }
          ]
        }
        """#.utf8)
        let trace = try JSONDecoder().decode(TurnTraceData.self, from: json)
        let resolved = trace.resolvedSteps
        #expect(resolved.count == 2)
        // 2026-12-01T10:00:00.000Z in epoch milliseconds (must NOT fall back to 0.0 / 1.0 near 1970).
        let expectedMs: TimeInterval = 1_796_119_200_000
        #expect(resolved[0].at == expectedMs)
        #expect(resolved[1].at == expectedMs)
    }

    @Test("Reply text separated by a tool call starts a new paragraph")
    func separatesTextBlocksAcrossToolCalls() {
        var reducer = StreamTurnReducer()
        reducer.start()
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "Now I'll build it."), nowMs: 1000)
        reducer.apply(StreamEventPayload(eventType: "tool_use_start", toolUseId: "call_1", toolName: "Bash"), nowMs: 1100)
        reducer.apply(StreamEventPayload(eventType: "tool_use_end", toolUseId: "call_1"), nowMs: 1200)
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "Next I'll check"), nowMs: 1300)
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: " the Dock."), nowMs: 1310)
        #expect(reducer.displayText == "Now I'll build it.\n\nNext I'll check the Dock.")
        // The server's text is untouched, so counts still line up with snapshots.
        #expect(reducer.partialText == "Now I'll build it.Next I'll check the Dock.")
        #expect(reducer.partialTextCount == reducer.partialText.count)
    }

    @Test("Block break never doubles existing newlines or applies before any text")
    func blockBreakEdgeCases() {
        #expect(StreamTurnReducer.joiningBlock("a", after: "", breakNeeded: true) == "a")
        #expect(StreamTurnReducer.joiningBlock("b", after: "x\n\n", breakNeeded: true) == "b")
        #expect(StreamTurnReducer.joiningBlock("\nb", after: "x\n", breakNeeded: true) == "\nb")
        #expect(StreamTurnReducer.joiningBlock("b", after: "x", breakNeeded: false) == "b")
        var reducer = StreamTurnReducer()
        reducer.start()
        reducer.apply(StreamEventPayload(eventType: "tool_use_start", toolUseId: "call_1", toolName: "Read"), nowMs: 1000)
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "First words"), nowMs: 1100)
        #expect(reducer.partialText == "First words")
        #expect(reducer.displayText == "First words")
    }

    @Test("A snapshot one character ahead is still adopted after a display-only paragraph break")
    func snapshotAfterBlockBreakIsAdopted() {
        var reducer = StreamTurnReducer()
        reducer.start()
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "ab"), nowMs: 1000)
        reducer.apply(StreamEventPayload(eventType: "tool_use_start", toolUseId: "c", toolName: "Bash"), nowMs: 1100)
        reducer.apply(StreamEventPayload(eventType: "text_delta", text: "cd"), nowMs: 1200)
        #expect(reducer.partialTextCount == 4)
        reducer.applySnapshot(StreamSnapshotPayload(partialText: "abcde", thinkingText: "", isThinking: false), nowMs: 1300)
        #expect(reducer.partialText == "abcde")
        #expect(reducer.displayText == "abcde")
    }

    @Test("Phase status texts from the server never show as the run label")
    func hidesPhaseStatusTexts() {
        var reducer = StreamTurnReducer()
        reducer.start()
        reducer.apply(StreamEventPayload(eventType: "status", statusText: "requesting"), nowMs: 1000)
        #expect(reducer.phaseLabel != "requesting")
        reducer.apply(StreamEventPayload(eventType: "status", statusText: "正在深入分析…"), nowMs: 1100)
        #expect(reducer.phaseLabel != "正在深入分析…")
        reducer.apply(StreamEventPayload(eventType: "status", statusText: "后台任务 2/3"), nowMs: 1200)
        #expect(reducer.phaseLabel == "后台任务 2/3")
    }

    @Test("hasThinkingText and collapsedThinkingText stay bounded and stable past the collapsed limit")
    func thinkingPreviewIsBoundedAndStable() {
        var reducer = StreamTurnReducer()
        #expect(!reducer.hasThinkingText)
        #expect(reducer.collapsedThinkingText(maxLines: 4, maxCharacters: 600) == "")

        reducer.apply(StreamEventPayload(eventType: "thinking_start"), nowMs: 1000)
        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "   \n  "), nowMs: 1010)
        #expect(!reducer.hasThinkingText)
        #expect(reducer.collapsedThinkingText(maxLines: 4, maxCharacters: 600) == "")

        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "line 1\nline 2"), nowMs: 1020)
        #expect(reducer.hasThinkingText)
        #expect(reducer.collapsedThinkingText(maxLines: 4, maxCharacters: 600) == reducer.combinedThinkingText)

        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "\nline 3\nline 4\nline 5"), nowMs: 1030)
        let cappedByLines = reducer.collapsedThinkingText(maxLines: 4, maxCharacters: 600)
        #expect(cappedByLines == "line 1\nline 2\nline 3\nline 4\nline 5")

        // Appending more lines beyond maxLines + 1 leaves collapsedThinkingText byte-identical.
        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "\nline 6\nline 7\nline 8"), nowMs: 1040)
        #expect(reducer.collapsedThinkingText(maxLines: 4, maxCharacters: 600) == cappedByLines)

        // Character limit also freezes single-line reasoning bursts cleanly.
        var longLine = StreamTurnReducer()
        longLine.apply(StreamEventPayload(eventType: "thinking_delta", text: String(repeating: "a", count: 80)), nowMs: 1000)
        let cappedByChars = longLine.collapsedThinkingText(maxLines: 4, maxCharacters: 50)
        #expect(cappedByChars.count == 50)
        longLine.apply(StreamEventPayload(eventType: "thinking_delta", text: String(repeating: "b", count: 120)), nowMs: 1010)
        #expect(longLine.collapsedThinkingText(maxLines: 4, maxCharacters: 50) == cappedByChars)
        #expect(longLine.latestThinkingTitle?.hasSuffix("…") == true)
        #expect(longLine.latestThinkingTitle?.count == 60)

        // Multi-step thinking preserves separator when within budget and stops cleanly at the budget.
        var multi = StreamTurnReducer()
        multi.apply(StreamEventPayload(eventType: "thinking_delta", text: "first"), nowMs: 1000)
        multi.apply(StreamEventPayload(eventType: "thinking_end"), nowMs: 1010)
        multi.apply(StreamEventPayload(eventType: "thinking_delta", text: "second"), nowMs: 1020)
        #expect(multi.collapsedThinkingText(maxLines: 4, maxCharacters: 600) == "first\n\nsecond")
        #expect(multi.collapsedThinkingText(maxLines: 2, maxCharacters: 600) == "first\n\nsecond")
        #expect(multi.collapsedThinkingText(maxLines: 1, maxCharacters: 600) == "first")
    }

    @Test("thinking_delta keeps updating title until first non-empty line finishes, then freezes it")
    func thinkingTitleFinalization() {
        var reducer = StreamTurnReducer()
        reducer.apply(StreamEventPayload(eventType: "thinking_start"), nowMs: 1000)
        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "  \n**标题"), nowMs: 1010)
        #expect(reducer.latestThinkingTitle == "标题")
        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "补充**\n正文第一行"), nowMs: 1020)
        #expect(reducer.latestThinkingTitle == "标题补充")
        #expect(StreamTurnReducer.hasFinalizedThinkingTitle(in: "  \n**标题补充**\n正文第一行"))
        reducer.apply(StreamEventPayload(eventType: "thinking_delta", text: "\n更多正文"), nowMs: 1030)
        #expect(reducer.latestThinkingTitle == "标题补充")
        #expect(!StreamTurnReducer.hasFinalizedThinkingTitle(in: "  \n   **  #  "))
    }

    @Test("CRLF newlines and long single-line thinking bursts freeze preview and title cleanly")
    func thinkingPreviewAndTitleHandleCRLFAndLongSingleLines() {
        var crlf = StreamTurnReducer()
        crlf.apply(StreamEventPayload(eventType: "thinking_delta", text: "标题行\r\n第二行\r\n第三行\r\n第四行\r\n第五行"), nowMs: 1000)
        #expect(crlf.latestThinkingTitle == "标题行")
        #expect(StreamTurnReducer.hasFinalizedThinkingTitle(in: "标题行\r\n第二行"))
        let capped = crlf.collapsedThinkingText(maxLines: 4, maxCharacters: 600)
        #expect(capped == "标题行\r\n第二行\r\n第三行\r\n第四行\r\n第五行")
        crlf.apply(StreamEventPayload(eventType: "thinking_delta", text: "\r\n第六行\r\n第七行"), nowMs: 1010)
        #expect(crlf.collapsedThinkingText(maxLines: 4, maxCharacters: 600) == capped)

        let over256 = String(repeating: "x", count: 300)
        #expect(StreamTurnReducer.hasFinalizedThinkingTitle(in: over256))
        #expect(StreamTurnReducer.extractThinkingTitle(from: String(repeating: " ", count: 300) + "后续标题") == "后续标题")
        #expect(StreamTurnReducer.extractThinkingTitle(from: "  \r\n  **  #  \r\n  真实标题\r\n正文") == "真实标题")
    }
}
