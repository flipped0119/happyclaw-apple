import Foundation
import HappyClawCore
import HappyClawKit

final class DemoEventConnection: EventTransportConnection, @unchecked Sendable {
    private let lock = NSLock()
    private var queue: [EventTransportFrame] = []
    private var closed = false
    private var waiter: CheckedContinuation<EventTransportFrame, any Error>?
    private let onOpen: @Sendable () -> [EventTransportFrame]
    private let onText: @Sendable (String) -> Void
    private let onClose: @Sendable () -> Void
    private let failProbePing: Bool

    init(
        failProbePing: Bool = false,
        onOpen: @escaping @Sendable () -> [EventTransportFrame],
        onText: @escaping @Sendable (String) -> Void = { _ in },
        onClose: @escaping @Sendable () -> Void
    ) {
        self.failProbePing = failProbePing
        self.onOpen = onOpen
        self.onText = onText
        self.onClose = onClose
    }

    func probePing(timeout: Duration) async throws {
        if failProbePing {
            throw URLError(.networkConnectionLost)
        }
    }

    func sendText(_ text: String) async throws { onText(text) }

    func open() async throws {
        let initial = onOpen()
        let pending: (CheckedContinuation<EventTransportFrame, any Error>, EventTransportFrame)? = lock.withLock {
            guard !closed else { return nil }
            queue.append(contentsOf: initial)
            if let w = waiter, !queue.isEmpty {
                waiter = nil
                return (w, queue.removeFirst())
            }
            return nil
        }
        if let pending {
            pending.0.resume(returning: pending.1)
        }
    }

    func push(_ frame: EventTransportFrame) {
        let pending: CheckedContinuation<EventTransportFrame, any Error>? = lock.withLock {
            guard !closed else { return nil }
            if let waiter {
                self.waiter = nil
                return waiter
            }
            queue.append(frame)
            return nil
        }
        pending?.resume(returning: frame)
    }

    func receive() async throws -> EventTransportFrame {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enum Action {
                    case yield(EventTransportFrame)
                    case close
                    case park
                }
                let action: Action = lock.withLock {
                    if closed { return .close }
                    if !queue.isEmpty { return .yield(queue.removeFirst()) }
                    waiter = continuation
                    return .park
                }
                switch action {
                case let .yield(frame):
                    continuation.resume(returning: frame)
                case .close:
                    continuation.resume(throwing: CancellationError())
                case .park:
                    break
                }
            }
        } onCancel: {
            close()
        }
    }

    func close() {
        let (didClose, pending): (Bool, CheckedContinuation<EventTransportFrame, any Error>?) = lock.withLock {
            guard !closed else { return (false, nil) }
            closed = true
            queue.removeAll()
            let pending = waiter
            waiter = nil
            return (true, pending)
        }
        guard didClose else { return }
        pending?.resume(throwing: CancellationError())
        // 回调可能获取 DemoHub 的锁；此处不能再持有连接锁。
        onClose()
    }
}

extension DemoHub {
    func makeEventConnection(for request: URLRequest) -> DemoEventConnection {
        let id = UUID()
        let queryItems = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems } ?? []
        let afterSeq = queryItems.first(where: { $0.name == "afterSeq" })?.value.flatMap(Int.init)
        let clientStreamId = queryItems.first(where: { $0.name == "streamId" })?.value

        let active = queryItems.first { $0.name == "activeChatJid" }?.value
        let connection = DemoEventConnection(
            failProbePing: configuration.simulateLiveResume,
            onOpen: { [weak self] in
                guard let self else { return [] }
                return self.handleSocketOpen(id: id, afterSeq: afterSeq, clientStreamId: clientStreamId)
            },
            onText: { [weak self] text in self?.handleControl(text, id: id) },
            onClose: { [weak self] in
                guard let self else { return }
                self.lock.withLock {
                    self.state.activeChats[id] = nil
                    self.state.wsConnections[id] = nil
                }
            }
        )
        lock.withLock {
            state.wsConnections[id] = connection
            state.activeChats[id] = active
        }
        return connection
    }

    private func handleSocketOpen(id: UUID, afterSeq: Int?, clientStreamId: String?) -> [EventTransportFrame] {
        lock.withLock {
            #if DEBUG
            scheduleAutoStreamIfNeededLocked()
            #endif
            if state.nextWSSeq == 0 {
                // Establish a non-zero initial cursor so reconnects carry `afterSeq` and receive `ws_resume_ack`.
                state.nextWSSeq = 1
            }

            let isReconnect = afterSeq != nil
            var forceGap = false
            if isReconnect && configuration.simulateLiveResume {
                appendSimulatedLiveResumeReplyLocked()
                state.nextWSSeq += 1
                forceGap = true
            }

            let streamMismatch = clientStreamId != nil && clientStreamId != state.streamId
            var frames: [EventTransportFrame] = []
            var replayed = 0
            var gap = forceGap || streamMismatch

            if let cursor = afterSeq, !gap {
                if cursor > state.nextWSSeq {
                    gap = true
                } else {
                    let buffered = state.wsReplayBuffer.filter { $0.seq > cursor }
                    if let oldest = state.wsReplayBuffer.first?.seq, cursor < oldest - 1 {
                        gap = true
                    } else {
                        for item in buffered {
                            frames.append(.text(item.text))
                        }
                        replayed = buffered.count
                    }
                }
            }

            let ack: [String: Any] = [
                "type": "ws_resume_ack",
                "afterSeq": afterSeq ?? 0,
                "latestSeq": state.nextWSSeq,
                "replayed": replayed,
                "gap": gap,
                "streamId": state.streamId,
            ]
            if let ackText = Self.serializeJSON(ack) {
                frames.insert(.text(ackText), at: 0)
            }
            if !isReconnect || gap {
                frames += snapshotsLocked(for: state.activeChats[id])
            }
            return frames
        }
    }

    private func handleControl(_ text: String, id: UUID) {
        guard let frame = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return }
        let jid = frame["chatJid"] as? String
        lock.withLock {
            guard let connection = state.wsConnections[id] else { return }
            switch frame["type"] as? String {
            case "set_active_chat": state.activeChats[id] = jid
            case "request_stream_snapshot":
                guard let jid, !jid.isEmpty else { return }
                for snapshot in snapshotsLocked(for: jid) { connection.push(snapshot) }
            default: break
            }
        }
    }

    private func snapshotsLocked(for jid: String?) -> [EventTransportFrame] {
        state.activeTurns.values.compactMap { turn in
            guard !turn.interrupted else { return nil }
            if let jid, jid != turn.sessionKey,
               jid.contains("#agent:") || !turn.sessionKey.hasPrefix(jid + "#agent:") { return nil }
            guard let text = Self.serializeJSON([
                "type": "stream_snapshot", "chatJid": turn.sessionKey, "runId": turn.runId,
                "snapshot": ["partialText": turn.partialText],
            ]) else { return nil }
            return .text(text)
        }
    }

    private func appendSimulatedLiveResumeReplyLocked() {
        guard let wsJid = state.workspaces.first?.jid,
              let sid = state.sessionsByWorkspace[wsJid]?.first?.id else { return }
        let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        state.liveResumeCount += 1
        let count = state.liveResumeCount
        let seq = state.nextIngestSequence
        state.nextIngestSequence += 1
        let reply = ChatMessage(
            id: "demo-resume-\(count)",
            chatJid: key,
            sender: "happyclaw",
            senderName: "HappyClaw",
            content: "离开期间的回复 \(count)",
            timestamp: String(format: "2026-12-06T23:59:%02dZ", min(count, 59)),
            isFromMe: true,
            ingestSequence: seq
        )
        state.messagesBySessionKey[key, default: []].append(reply)
    }

    /// Broadcasts a real server-format JSON frame with a monotonic `seq` to all connected clients.
    public func broadcastWSFrame(_ rawPayload: [String: Any]) {
        lock.withLock { broadcastWSFrameLocked(rawPayload) }
    }

    /// 调用方须持有 `lock`。状态更新与帧入队共用同一临界区，保持序号及轮次事件顺序。
    func broadcastWSFrameLocked(_ rawPayload: [String: Any]) {
        if let event = rawPayload["event"] as? [String: Any], event["eventType"] as? String == "text_delta",
           let jid = rawPayload["chatJid"] as? String, let text = event["text"] as? String {
            state.activeTurns[jid]?.partialText += text
        }
        var payload = rawPayload
        let seq = state.nextWSSeq + 1
        payload["seq"] = seq
        guard let text = Self.serializeJSON(payload) else { return }
        state.nextWSSeq = seq
        state.wsReplayBuffer.append(BufferedFrame(seq: seq, text: text))
        if state.wsReplayBuffer.count > 256 {
            state.wsReplayBuffer.removeFirst(state.wsReplayBuffer.count - 256)
        }
        for connection in state.wsConnections.values {
            connection.push(.text(text))
        }
    }

    func interruptActiveTurn(runtimeJid: String) -> Bool {
        let turn: ActiveTurnState? = lock.withLock {
            guard var active = state.activeTurns[runtimeJid] else { return nil }
            active.interrupted = true
            state.activeTurns[runtimeJid] = active
            return active
        }
        guard let turn else { return false }
        turn.task.cancel()
        return true
    }

    /// 调用方须持有 `lock`，确保任务发布首帧之前本轮已登记。
    func startScriptedTurnLocked(
        workspaceJid: String,
        sessionId: String,
        sessionKey: String,
        runId: String,
        prompt: String,
        long: Bool? = nil
    ) {
        let delayMs = configuration.replyStepDelayMs
        let streamsLong = long ?? configuration.longReplies
        let task = Task { [weak self] in
            guard let self else { return }
            #if DEBUG
            if streamsLong {
                await self.runLongScriptedTurn(
                    workspaceJid: workspaceJid, sessionId: sessionId, sessionKey: sessionKey,
                    runId: runId, prompt: prompt
                )
                return
            }
            #endif
            _ = streamsLong
            await self.runScriptedTurn(
                workspaceJid: workspaceJid,
                sessionId: sessionId,
                sessionKey: sessionKey,
                runId: runId,
                prompt: prompt,
                delayMs: delayMs
            )
        }
        state.activeTurns[sessionKey] = ActiveTurnState(
            runId: runId,
            sessionKey: sessionKey,
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            task: task
        )
    }

    private func runScriptedTurn(
        workspaceJid: String,
        sessionId: String,
        sessionKey: String,
        runId: String,
        prompt: String,
        delayMs: Int
    ) async {
        func pause(_ multiplier: Int = 1) async -> Bool {
            if delayMs > 0 {
                try? await Task.sleep(for: .milliseconds(delayMs * multiplier))
            } else {
                await Task.yield()
            }
            return !Task.isCancelled && !isInterrupted(sessionKey: sessionKey, runId: runId)
        }

        let toolId = "demo-tool-\(runId.suffix(6))"
        let turnId = "demo-turn-\(runId.suffix(8))"

        broadcastWSFrame([
            "type": "run_started",
            "chatJid": sessionKey,
            "runId": runId,
        ])
        broadcastWSFrame([
            "type": "stream_event",
            "chatJid": sessionKey,
            "event": [
                "eventType": "thinking_delta",
                "text": "正在理解你的意图并检索工作区上下文与持久记忆…",
            ],
        ])

        guard await pause(2) else {
            finishInterruptedTurn(workspaceJid: workspaceJid, sessionId: sessionId, sessionKey: sessionKey, runId: runId, turnId: turnId, toolId: toolId)
            return
        }

        broadcastWSFrame([
            "type": "stream_event",
            "chatJid": sessionKey,
            "event": [
                "eventType": "tool_use_start",
                "toolUseId": toolId,
                "toolName": "workspace_memory_search",
                "toolInputSummary": "检索工作区记忆与模块清单",
            ],
        ])

        guard await pause(2) else {
            finishInterruptedTurn(workspaceJid: workspaceJid, sessionId: sessionId, sessionKey: sessionKey, runId: runId, turnId: turnId, toolId: toolId)
            return
        }

        broadcastWSFrame([
            "type": "stream_event",
            "chatJid": sessionKey,
            "event": [
                "eventType": "tool_result",
                "toolUseId": toolId,
                "toolName": "workspace_memory_search",
                "toolResultPreview": "命中 4 条工作区记忆与 15 个功能模块",
                "resultFacts": ["lines": 4, "files": 3],
                "isError": false,
            ],
        ])

        let replyChunks = [
            "已收到你的请求：**「\(prompt)」**。\n\n",
            "在当前 DemoHub 模拟服务端中，所有请求均通过真实的 `HTTPTransport` 与 `EventTransport` 管线处理：\n",
            "- 切换底部导航栏查看 **对话 / 自动化 / 设置与平台**\n",
            "- 进入「外观与液态玻璃」实时切换 **Claude 暖陶土 / HappyClaw 翡翠青 / 极简石墨** 色板\n",
            "- 点击右上角按钮打开 **半屏检查器** 查看上下文用量、工作区文件与模型切换。",
        ]
        var fullText = ""
        for chunk in replyChunks {
            guard await pause(1) else {
                finishInterruptedTurn(workspaceJid: workspaceJid, sessionId: sessionId, sessionKey: sessionKey, runId: runId, turnId: turnId, toolId: toolId, partialText: fullText)
                return
            }
            fullText += chunk
            broadcastWSFrame([
                "type": "stream_event",
                "chatJid": sessionKey,
                "event": [
                    "eventType": "text_delta",
                    "text": chunk,
                ],
            ])
        }

        let nowMs = Date().timeIntervalSince1970 * 1000
        let steps: [StreamingStep] = [
            StreamingStep(
                id: "demo-think-\(runId)",
                kind: .thinking,
                at: nowMs - 1_200,
                endedAt: nowMs - 800,
                status: .done,
                text: "正在理解你的意图并检索工作区上下文与持久记忆…",
                title: "检索工作区上下文与持久记忆",
                durationMs: 400
            ),
            StreamingStep(
                id: toolId,
                kind: .tool,
                at: nowMs - 800,
                endedAt: nowMs - 300,
                status: .done,
                toolUseId: toolId,
                toolName: "workspace_memory_search",
                summary: "检索工作区记忆与模块清单",
                resultPreview: "命中 4 条工作区记忆与 15 个功能模块",
                resultFacts: StepResultFacts(lines: 4, files: 3)
            ),
        ]

        let completed = completeScriptedTurn(
            workspaceJid: workspaceJid, sessionId: sessionId, sessionKey: sessionKey, runId: runId,
            turnId: turnId, fullText: fullText, steps: steps,
            thinking: "正在理解你的意图并检索工作区上下文与持久记忆…", thinkingDurationMs: 400
        )
        if !completed {
            finishInterruptedTurn(workspaceJid: workspaceJid, sessionId: sessionId, sessionKey: sessionKey, runId: runId, turnId: turnId, toolId: toolId, partialText: fullText)
        }
    }

    /// Persists the finished reply and broadcasts `run_finished`, `new_message`, `message_trace`
    /// and `context_usage`; `false` when the turn was interrupted or replaced meanwhile.
    func completeScriptedTurn(
        workspaceJid: String,
        sessionId: String,
        sessionKey: String,
        runId: String,
        turnId: String,
        fullText: String,
        steps: [StreamingStep],
        thinking: String?,
        thinkingDurationMs: Int?
    ) -> Bool {
        let now = isoNow()
        return lock.withLock {
            guard let turn = state.activeTurns[sessionKey], turn.runId == runId, !turn.interrupted else { return false }
            let seq = state.nextIngestSequence
            state.nextIngestSequence += 1
            let msg = ChatMessage(
                id: "demo-a-\(UUID().uuidString.prefix(8).lowercased())",
                chatJid: sessionKey,
                sender: "__assistant__",
                senderName: "HappyClaw",
                content: fullText,
                timestamp: now,
                isFromMe: true,
                turnId: turnId,
                hasTrace: true,
                sourceKind: "sdk_final",
                steps: steps,
                ingestSequence: seq
            )
            state.messagesBySessionKey[sessionKey, default: []].append(msg)
            state.turnTracesByKey["\(sessionKey)::\(turnId)"] = TurnTraceData(
                turnId: turnId,
                thinking: thinking,
                thinkingDurationMs: thinkingDurationMs,
                steps: steps,
                createdAt: now
            )
            let prevUsed = state.contextUsageBySessionKey[sessionKey]?.usedTokens ?? 48_200
            let nextUsed = min(195_000, prevUsed + max(400, fullText.count * 2))
            let usage = ContextUsage(
                usedTokens: nextUsed,
                contextWindow: 200_000,
                percentage: Double(nextUsed) / 2_000.0,
                model: "claude-opus-4-6",
                updatedAt: now
            )
            state.contextUsageBySessionKey[sessionKey] = usage
            publishFinishedTurnLocked(sessionKey: sessionKey, runId: runId, reason: "completed", at: now)
            broadcastWSFrameLocked([
                "type": "new_message",
                "chatJid": workspaceJid,
                "agentId": sessionId,
                "message": encodeMessageDict(msg),
            ])
            broadcastWSFrameLocked([
                "type": "message_trace",
                "chatJid": workspaceJid,
                "agentId": sessionId,
                "messageChatJid": sessionKey,
                "messageId": msg.id,
                "turnId": turnId,
            ])
            broadcastWSFrameLocked([
                "type": "context_usage",
                "chatJid": workspaceJid,
                "agentId": sessionId,
                "usage": encodeContextUsageDict(usage),
            ])
            return true
        }
    }

    private func finishInterruptedTurn(
        workspaceJid: String,
        sessionId: String,
        sessionKey: String,
        runId: String,
        turnId: String,
        toolId: String,
        partialText: String = ""
    ) {
        let now = isoNow()
        let nowMs = Date().timeIntervalSince1970 * 1000
        let stoppedSteps: [StreamingStep] = [
            StreamingStep(
                id: toolId,
                kind: .tool,
                at: nowMs - 400,
                endedAt: nowMs,
                status: .error,
                outcome: .stopped,
                toolUseId: toolId,
                toolName: "workspace_memory_search",
                resultPreview: "已停止"
            ),
        ]
        lock.withLock {
            guard state.activeTurns[sessionKey]?.runId == runId else { return }
            if !partialText.isEmpty {
                let seq = state.nextIngestSequence
                state.nextIngestSequence += 1
                let msg = ChatMessage(
                    id: "demo-a-stop-\(UUID().uuidString.prefix(8).lowercased())",
                    chatJid: sessionKey,
                    sender: "__assistant__",
                    senderName: "HappyClaw",
                    content: partialText,
                    timestamp: now,
                    isFromMe: true,
                    turnId: turnId,
                    hasTrace: true,
                    sourceKind: "interrupt_partial",
                    finalizationReason: "interrupted",
                    steps: stoppedSteps,
                    ingestSequence: seq
                )
                state.messagesBySessionKey[sessionKey, default: []].append(msg)
                state.turnTracesByKey["\(sessionKey)::\(turnId)"] = TurnTraceData(
                    turnId: turnId,
                    steps: stoppedSteps,
                    createdAt: now
                )
                broadcastWSFrameLocked([
                    "type": "new_message",
                    "chatJid": workspaceJid,
                    "agentId": sessionId,
                    "message": encodeMessageDict(msg),
                ])
            }
            publishFinishedTurnLocked(sessionKey: sessionKey, runId: runId, reason: "interrupted", at: now)
        }
    }

    /// 在收到终态的客户端发来下一条请求前，将会话恢复为空闲。
    private func publishFinishedTurnLocked(sessionKey: String, runId: String, reason: String, at timestamp: String) {
        state.activeTurns.removeValue(forKey: sessionKey)
        broadcastWSFrameLocked([
            "type": "run_finished",
            "chatJid": sessionKey,
            "runId": runId,
            "reason": reason,
            "finishedAt": timestamp,
        ])
    }

    private func isInterrupted(sessionKey: String, runId: String) -> Bool {
        lock.withLock {
            state.activeTurns[sessionKey]?.runId == runId && state.activeTurns[sessionKey]?.interrupted == true
        }
    }

    private static func serializeJSON(_ object: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
