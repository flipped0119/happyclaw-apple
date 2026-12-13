#if DEBUG
import Foundation
import HappyClawKit

/// A long, realistic streamed reply for freeze hunting (`--demo-long-reply`, `--demo-autostream`):
/// thinking first, then ~16k characters of rich Markdown in 2–6 character tokens every
/// `streamTokenIntervalMs`, with tool calls (start, pause, result) between sections.
extension DemoHub {
    /// Text and tool-call positions of one long reply.
    struct LongReplyScript: Equatable {
        var text: String
        /// Character offsets after which a tool call runs, ascending.
        var toolCallOffsets: [Int]

        static func make(seed: Int, hugeCode: Bool = false) -> LongReplyScript {
            if hugeCode {
                // One 400-line block streamed token by token, between two short paragraphs.
                let intro = "先给出完整实现，再解释关键改动。"
                let text = intro + "\n\n" + HappyClawStressFixtures.hugeCodeFence(seed, lines: 400)
                    + "\n\n关键改动在第 3、10、17 行附近：测量放到后台，主线程只读结果。"
                return LongReplyScript(text: text, toolCallOffsets: [intro.count])
            }
            var sections: [String] = []
            for offset in 0..<6 {
                sections.append(HappyClawStressFixtures.richAssistantContent(seed * 7 + offset * 2 + 1))
            }
            var text = ""
            var offsets: [Int] = []
            for section in sections {
                if !text.isEmpty {
                    offsets.append(text.count)
                    text += "\n\n"
                }
                text += section
            }
            return LongReplyScript(text: text, toolCallOffsets: offsets)
        }

        /// Splits `text` into tokens of 2–6 characters, deterministically.
        static func tokens(of text: String) -> [String] {
            var result: [String] = []
            var current = ""
            var size = 3
            var counter = 0
            for character in text {
                current.append(character)
                if current.count >= size {
                    result.append(current)
                    current = ""
                    counter += 1
                    size = 2 + (counter * 7) % 5
                }
            }
            if !current.isEmpty { result.append(current) }
            return result
        }
    }

    /// Kicks off `autoStreamTurns` long replies in the primary session once a client is connected.
    func scheduleAutoStreamIfNeededLocked() {
        guard let delay = configuration.autoStreamDelaySeconds, !state.autoStreamScheduled,
              let wsJid = state.workspaces.first?.jid,
              let sid = state.sessionsByWorkspace[wsJid]?.first?.id else { return }
        state.autoStreamScheduled = true
        let turns = configuration.autoStreamTurns
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            for turn in 0..<turns {
                guard let self, !Task.isCancelled else { return }
                let task: Task<Void, Never>? = self.lock.withLock {
                    guard self.state.activeTurns[key] == nil else { return nil }
                    let runId = "demo-auto-\(turn)-\(UUID().uuidString.prefix(6).lowercased())"
                    self.startScriptedTurnLocked(
                        workspaceJid: wsJid, sessionId: sid, sessionKey: key, runId: runId,
                        prompt: "自动长回复压测 #\(turn + 1)", long: true
                    )
                    return self.state.activeTurns[key]?.task
                }
                await task?.value
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func runLongScriptedTurn(
        workspaceJid: String,
        sessionId: String,
        sessionKey: String,
        runId: String,
        prompt: String
    ) async {
        let interval = configuration.streamTokenIntervalMs
        let turnId = "demo-turn-\(runId.suffix(8))"
        let script = LongReplyScript.make(seed: prompt.count % 97, hugeCode: configuration.hugeCodeBlocks)
        let startMs = Date().timeIntervalSince1970 * 1000
        var steps: [StreamingStep] = []
        var fullText = ""
        func stillRunning() -> Bool {
            !Task.isCancelled && !lock.withLock {
                state.activeTurns[sessionKey]?.runId != runId || state.activeTurns[sessionKey]?.interrupted == true
            }
        }
        func send(_ event: [String: Any]) {
            broadcastWSFrame(["type": "stream_event", "chatJid": sessionKey, "event": event])
        }
        func interrupted() {
            finishLongTurn(workspaceJid: workspaceJid, sessionId: sessionId, sessionKey: sessionKey,
                           runId: runId, turnId: turnId, partialText: fullText, steps: steps)
        }

        broadcastWSFrame(["type": "run_started", "chatJid": sessionKey, "runId": runId])
        let thinking = "先确认卡顿发生在哪个阶段：快照应用、行配置还是 Markdown 解析；再对照 Instruments 的主线程热点逐个排除。"
        for token in LongReplyScript.tokens(of: thinking) {
            guard stillRunning() else { return interrupted() }
            send(["eventType": "thinking_delta", "text": token])
            try? await Task.sleep(for: .milliseconds(interval))
        }
        steps.append(StreamingStep(id: "long-think-\(runId)", kind: .thinking, at: startMs,
                                   endedAt: Date().timeIntervalSince1970 * 1000, status: .done,
                                   text: thinking, title: "定位卡顿阶段"))

        var pendingTools = script.toolCallOffsets[...]
        var streamedCount = 0
        for token in LongReplyScript.tokens(of: script.text) {
            guard stillRunning() else { return interrupted() }
            if let next = pendingTools.first, streamedCount >= next {
                pendingTools.removeFirst()
                let toolId = "long-tool-\(runId.suffix(6))-\(steps.count)"
                let at = Date().timeIntervalSince1970 * 1000
                send(["eventType": "tool_use_start", "toolUseId": toolId, "toolName": "Grep",
                      "toolInputSummary": "搜索 layoutSubviews 调用 #\(steps.count)"])
                try? await Task.sleep(for: .milliseconds(interval * 18))
                send(["eventType": "tool_result", "toolUseId": toolId, "toolName": "Grep",
                      "toolResultPreview": "找到 \(steps.count + 2) 处匹配", "resultFacts": ["lines": steps.count * 4 + 1, "files": 2],
                      "isError": false])
                steps.append(StreamingStep(id: toolId, kind: .tool, at: at, endedAt: Date().timeIntervalSince1970 * 1000,
                                           status: .done, toolUseId: toolId, toolName: "Grep",
                                           summary: "搜索 layoutSubviews 调用", resultPreview: "找到 \(steps.count + 1) 处匹配"))
            }
            fullText += token
            streamedCount += token.count
            send(["eventType": "text_delta", "text": token])
            try? await Task.sleep(for: .milliseconds(interval))
        }

        let completed = completeScriptedTurn(
            workspaceJid: workspaceJid, sessionId: sessionId, sessionKey: sessionKey, runId: runId,
            turnId: turnId, fullText: fullText, steps: steps, thinking: thinking,
            thinkingDurationMs: Int(Date().timeIntervalSince1970 * 1000 - startMs)
        )
        if !completed { interrupted() }
    }

    private func finishLongTurn(
        workspaceJid: String, sessionId: String, sessionKey: String, runId: String,
        turnId: String, partialText: String, steps: [StreamingStep]
    ) {
        let now = isoNow()
        lock.withLock {
            guard state.activeTurns[sessionKey]?.runId == runId else { return }
            if !partialText.isEmpty {
                let seq = state.nextIngestSequence
                state.nextIngestSequence += 1
                let msg = ChatMessage(
                    id: "demo-a-stop-\(UUID().uuidString.prefix(8).lowercased())", chatJid: sessionKey,
                    sender: "__assistant__", senderName: "HappyClaw", content: partialText, timestamp: now,
                    isFromMe: true, turnId: turnId, hasTrace: !steps.isEmpty, sourceKind: "interrupt_partial",
                    finalizationReason: "interrupted", steps: steps.isEmpty ? nil : steps, ingestSequence: seq
                )
                state.messagesBySessionKey[sessionKey, default: []].append(msg)
                broadcastWSFrameLocked(["type": "new_message", "chatJid": workspaceJid, "agentId": sessionId,
                                        "message": encodeMessageDict(msg)])
            }
            state.activeTurns.removeValue(forKey: sessionKey)
            broadcastWSFrameLocked(["type": "run_finished", "chatJid": sessionKey, "runId": runId,
                                    "reason": "interrupted", "finishedAt": now])
        }
    }
}
#endif
