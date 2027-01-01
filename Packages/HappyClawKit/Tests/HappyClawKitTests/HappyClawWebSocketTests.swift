import Synchronization
import Foundation
import Testing
@testable import HappyClawKit

private actor MockWebSocketScript {
    struct Attempt: Sendable {
        let openError: (any Error)?
        let messages: [WebSocketRawMessage]
        let receiveError: (any Error)?
    }

    private var attempts: [Attempt]
    private(set) var recordedRequests: [URLRequest] = []
    private(set) var recordedBackoffs: [UInt64] = []

    init(attempts: [Attempt]) {
        self.attempts = attempts
    }

    func nextAttempt(for request: URLRequest) -> Attempt {
        recordedRequests.append(request)
        if attempts.isEmpty {
            return Attempt(openError: URLError(.cannotConnectToHost), messages: [], receiveError: nil)
        }
        return attempts.removeFirst()
    }

    func recordBackoff(_ seconds: UInt64) {
        recordedBackoffs.append(seconds)
    }
}

private actor TransportState {
    private var messages: [WebSocketRawMessage] = []
    private var receiveError: (any Error)?
    private var closed = false
    private var waitContinuation: CheckedContinuation<Void, any Error>?

    func load(_ attempt: MockWebSocketScript.Attempt) {
        messages = attempt.messages
        receiveError = attempt.receiveError
    }

    func nextMessage() async throws -> WebSocketRawMessage {
        if closed {
            throw CancellationError()
        }
        if !messages.isEmpty {
            return messages.removeFirst()
        }
        if let receiveError {
            throw receiveError
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            if closed {
                continuation.resume(throwing: CancellationError())
            } else {
                waitContinuation = continuation
            }
        }
        throw CancellationError()
    }

    func close() {
        closed = true
        let pending = waitContinuation
        waitContinuation = nil
        pending?.resume(throwing: CancellationError())
    }
}

private final class TransportCloseCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }
    func record() { lock.withLock { count += 1 } }
}

/// Lets tests hold a reconnect in backoff without relying on wall-clock sleeps.
private final class BackoffGate: Sendable {
    let delays: AsyncStream<UInt64>
    private let delayContinuation: AsyncStream<UInt64>.Continuation
    /// One waiter per sleep. An `AsyncStream` of resumes would not do: cancelling the task that
    /// iterates it finishes the whole stream, so after `resume()` cancels a sleep every later
    /// sleep would return at once and the client would run an extra attempt.
    private let state = Mutex<(waiters: [UInt64: CheckedContinuation<Void, Never>], pending: Int, next: UInt64)>(
        (waiters: [:], pending: 0, next: 0))

    init() {
        (delays, delayContinuation) = AsyncStream.makeStream(of: UInt64.self)
    }

    func sleep(_ seconds: UInt64) async {
        let id = state.withLock { s -> UInt64 in s.next += 1; return s.next }
        delayContinuation.yield(seconds)
        await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let resumeNow = state.withLock { s -> Bool in
                    if Task.isCancelled { return true }
                    if s.pending > 0 { s.pending -= 1; return true }
                    s.waiters[id] = c
                    return false
                }
                if resumeNow { c.resume() }
            }
        } onCancel: {
            state.withLock { $0.waiters.removeValue(forKey: id) }?.resume()
        }
    }

    /// Releases the oldest waiting sleep, or the next one to start.
    func resume() {
        let waiter = state.withLock { s -> CheckedContinuation<Void, Never>? in
            guard let id = s.waiters.keys.min() else { s.pending += 1; return nil }
            return s.waiters.removeValue(forKey: id)
        }
        waiter?.resume()
    }
}

/// Holds a transport's `open()` until the test releases it, to pin a handshake in flight.
private final class HandshakeGate: Sendable {
    private let opening: AsyncStream<Void>
    private let openingContinuation: AsyncStream<Void>.Continuation
    private let releases: AsyncStream<Void>
    private let releaseContinuation: AsyncStream<Void>.Continuation

    init() {
        (opening, openingContinuation) = AsyncStream.makeStream(of: Void.self)
        (releases, releaseContinuation) = AsyncStream.makeStream(of: Void.self)
    }

    func enter() async {
        openingContinuation.yield(())
        for await _ in releases { break }
    }

    func waitUntilOpening() async {
        for await _ in opening { break }
    }

    func release() { releaseContinuation.yield(()) }
}

private final class HeldTransport: WebSocketTransport {
    private let inner: ScriptedTransport
    private let gate: HandshakeGate

    init(inner: ScriptedTransport, gate: HandshakeGate) {
        self.inner = inner
        self.gate = gate
    }

    func open() async throws {
        await gate.enter()
        try await inner.open()
    }

    func receive() async throws -> WebSocketRawMessage { try await inner.receive() }
    func close() { inner.close() }
}

private final class ScriptedTransport: WebSocketTransport {
    private let request: URLRequest
    private let script: MockWebSocketScript
    private let state = TransportState()
    private let closeCounter: TransportCloseCounter?

    init(request: URLRequest, script: MockWebSocketScript, closeCounter: TransportCloseCounter? = nil) {
        self.request = request
        self.script = script
        self.closeCounter = closeCounter
    }

    func open() async throws {
        let attempt = await script.nextAttempt(for: request)
        await state.load(attempt)
        if let openError = attempt.openError {
            throw openError
        }
    }

    func receive() async throws -> WebSocketRawMessage {
        try await state.nextMessage()
    }

    func close() {
        closeCounter?.record()
        Task { await state.close() }
    }
}

@Suite("HappyClawWebSocketClient")
struct HappyClawWebSocketTests {
    @Test("Parses new_message, agent_reply, run lifecycle, and agent_error frames")
    func parsesStandardFrames() {
        let newMessageJSON = """
        {
          "type": "new_message",
          "chatJid": "web:w1#agent:s1",
          "message": {
            "id": "m1",
            "chat_jid": "web:w1#agent:s1",
            "sender": "u1",
            "sender_name": "Alice",
            "content": "hello",
            "timestamp": "2026-12-05T08:00:00Z",
            "is_from_me": false
          }
        }
        """
        if case let .newMessage(chatJid, msg) = HappyClawWebSocketClient.parseFrame(newMessageJSON) {
            #expect(chatJid == "web:w1#agent:s1")
            #expect(msg.id == "m1")
            #expect(msg.content == "hello")
        } else {
            Issue.record("Expected newMessage")
        }

        let replyJSON = #"{"type":"agent_reply","chatJid":"web:w1#agent:s1","text":"done","runId":"r1"}"#
        if case let .agentReply(chatJid, text, runId) = HappyClawWebSocketClient.parseFrame(replyJSON) {
            #expect(chatJid == "web:w1#agent:s1")
            #expect(text == "done")
            #expect(runId == "r1")
        } else {
            Issue.record("Expected agentReply")
        }

        let startedJSON = #"{"type":"run_started","chatJid":"web:w1#agent:s1","runId":"r1"}"#
        if case let .runStarted(chatJid, runId) = HappyClawWebSocketClient.parseFrame(startedJSON) {
            #expect(chatJid == "web:w1#agent:s1")
            #expect(runId == "r1")
        } else {
            Issue.record("Expected runStarted")
        }

        let finishedJSON = #"{"type":"run_finished","chatJid":"web:w1#agent:s1","runId":"r1"}"#
        if case let .runFinished(chatJid, runId) = HappyClawWebSocketClient.parseFrame(finishedJSON) {
            #expect(chatJid == "web:w1#agent:s1")
            #expect(runId == "r1")
        } else {
            Issue.record("Expected runFinished")
        }

        let errorJSON = #"{"type":"agent_error","chatJid":"web:w1#agent:s1","error":"rate limited"}"#
        if case let .agentError(chatJid, message, runId) = HappyClawWebSocketClient.parseFrame(errorJSON) {
            #expect(chatJid == "web:w1#agent:s1")
            #expect(message == "rate limited")
            #expect(runId == nil)
        } else {
            Issue.record("Expected agentError")
        }
    }

    @Test("Ignores unknown or malformed frames safely")
    func ignoresUnknownAndInvalidFrames() {
        #expect(HappyClawWebSocketClient.parseFrame("not-json") == nil)
        #expect(HappyClawWebSocketClient.parseFrame(#"{"type":"pong"}"#) == nil)
        #expect(HappyClawWebSocketClient.parseFrame(#"{"type":"stream_event"}"#) == nil)
    }

    @Test("D9：每次 WebSocket 重连退避在当前档位的 50%～100% 内，最长 16 秒",
          arguments: [1, 2, 4, 8, 16, 32] as [UInt64])
    func retryBackoffJitterStaysWithinBounds(_ baseSeconds: UInt64) {
        let maxMilliseconds = Int64(min(baseSeconds, 16)) * 1_000
        let lower = Duration.milliseconds(maxMilliseconds / 2)
        let upper = Duration.milliseconds(maxMilliseconds)
        #expect(HappyClawWebSocketClient.jitteredBackoffDelay(baseSeconds: baseSeconds) { $0.lowerBound } == lower)
        #expect(HappyClawWebSocketClient.jitteredBackoffDelay(baseSeconds: baseSeconds) { $0.upperBound } == upper)
        for _ in 0..<8 {
            let delay = HappyClawWebSocketClient.jitteredBackoffDelay(baseSeconds: baseSeconds)
            #expect((lower...upper).contains(delay))
        }
    }

    @Test("Failed handshakes never emit connected and escalate backoff exponentially")
    func failedHandshakesEscalateBackoffWithoutConnected() async {
        let script = MockWebSocketScript(attempts: [])
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { req in ScriptedTransport(request: req, script: script) },
            sleepHandler: { seconds in await script.recordBackoff(seconds) }
        )

        let stream = await client.events()
        var connectedCount = 0
        var disconnectedCount = 0

        eventLoop: for await event in stream {
            switch event {
            case .connected:
                connectedCount += 1
            case .disconnected:
                disconnectedCount += 1
                if disconnectedCount >= 7 {
                    await client.disconnect()
                    break eventLoop
                }
            default:
                break
            }
        }

        let backoffs = await script.recordedBackoffs
        #expect(connectedCount == 0)
        #expect(backoffs.count >= 6)
        #expect(Array(backoffs.prefix(6)) == [1, 2, 4, 8, 16, 16])
    }

    @Test("A frame followed by an immediate drop keeps escalating backoff (reset needs 10 s of uptime)")
    func shortLivedConnectionKeepsBackoff() async {
        let script = MockWebSocketScript(attempts: [
            .init(openError: URLError(.timedOut), messages: [], receiveError: nil),
            .init(openError: URLError(.timedOut), messages: [], receiveError: nil),
            .init(
                openError: nil,
                messages: [.text(#"{"type":"run_started","chatJid":"web:w1#agent:s1","runId":"r1"}"#)],
                receiveError: URLError(.networkConnectionLost)
            ),
            .init(openError: nil, messages: [], receiveError: nil),
        ])
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { req in ScriptedTransport(request: req, script: script) },
            sleepHandler: { seconds in await script.recordBackoff(seconds) }
        )

        let stream = await client.events()
        var kinds: [String] = []
        var connectedCount = 0

        eventLoop: for await event in stream {
            switch event {
            case .connected:
                kinds.append("connected")
                connectedCount += 1
                if connectedCount == 2 {
                    await client.disconnect()
                    break eventLoop
                }
            case .disconnected:
                kinds.append("disconnected")
            case .runStarted:
                kinds.append("runStarted")
            default:
                break
            }
        }

        let backoffs = await script.recordedBackoffs
        let requests = await script.recordedRequests
        #expect(kinds == ["disconnected", "disconnected", "connected", "runStarted", "disconnected", "connected"])
        #expect(backoffs == [1, 2, 4])
        #expect(requests.first?.url?.absoluteString == "wss://claw.example.com/ws?resume=1")
        #expect(requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer tok.sig")
        #expect(requests.first?.value(forHTTPHeaderField: "Origin") == nil)
        #expect(requests.first?.value(forHTTPHeaderField: "Sec-Fetch-Site") == nil)
    }

    @Test("disconnect() cancels active backoff sleep and finishes event stream")
    func disconnectCancelsBackoffSleep() async {
        let script = MockWebSocketScript(attempts: [])
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { req in ScriptedTransport(request: req, script: script) },
            sleepHandler: { _ in
                try await Task.sleep(for: .seconds(60))
            }
        )

        let stream = await client.events()
        var sawDisconnected = false
        for await event in stream {
            if case .disconnected = event {
                sawDisconnected = true
                await client.disconnect()
            }
        }

        #expect(sawDisconnected == true)
    }

    @Test("Resolves new_message runtime JID from message.chat_jid when top-level chatJid lacks #agent:")
    func resolvesNewMessageRuntimeJid() throws {
        let json = """
        {
          "type": "new_message",
          "chatJid": "web:w1",
          "message": {
            "id": "m-runtime",
            "chat_jid": "web:w1#agent:s9",
            "sender": "assistant",
            "sender_name": "HappyClaw",
            "content": "不要丢这条消息",
            "timestamp": "2026-12-06T01:00:00Z",
            "is_from_me": true,
            "has_trace": true,
            "turn_id": "turn-42",
            "source_kind": "sdk_final"
          }
        }
        """
        let parsed = try #require(HappyClawWebSocketClient.parseFrame(json))
        guard case let .newMessage(chatJid, msg) = parsed else {
            Issue.record("Expected newMessage")
            return
        }
        #expect(chatJid == "web:w1#agent:s9")
        #expect(msg.id == "m-runtime")
        #expect(msg.hasTrace == true)
        #expect(msg.turnId == "turn-42")
        #expect(msg.sourceKind == "sdk_final")
    }

    @Test("Parses message_deleted, message_trace, active_run_snapshot, stream_snapshot, and follow_up_update frames")
    func parsesBuild5RealtimeFrames() throws {
        let delJSON = #"{"type":"message_deleted","chatJid":"web:w1","messageChatJid":"web:w1#agent:s2","messageId":"m-del-1"}"#
        if case let .messageDeleted(chatJid, messageId) = HappyClawWebSocketClient.parseFrame(delJSON) {
            #expect(chatJid == "web:w1#agent:s2")
            #expect(messageId == "m-del-1")
        } else {
            Issue.record("Expected messageDeleted")
        }

        let traceJSON = #"{"type":"message_trace","chatJid":"web:w1","messageChatJid":"web:w1#agent:s2","messageId":"m-9","turnId":"t-99"}"#
        if case let .messageTrace(chatJid, messageId, turnId) = HappyClawWebSocketClient.parseFrame(traceJSON) {
            #expect(chatJid == "web:w1#agent:s2")
            #expect(messageId == "m-9")
            #expect(turnId == "t-99")
        } else {
            Issue.record("Expected messageTrace")
        }

        let activeRunsJSON = """
        {
          "type": "active_run_snapshot",
          "runs": [{"chatJid": "web:w1#agent:s2", "runId": "r-7", "startedAt": "2026-12-06T01:00:00Z", "phase": "running"}],
          "queuedChatJids": ["web:w1#agent:s3"]
        }
        """
        if case let .activeRunSnapshot(runs, queued, _) = HappyClawWebSocketClient.parseFrame(activeRunsJSON) {
            #expect(runs.count == 1)
            #expect(runs[0].chatJid == "web:w1#agent:s2")
            #expect(runs[0].runId == "r-7")
            #expect(queued == ["web:w1#agent:s3"])
        } else {
            Issue.record("Expected activeRunSnapshot")
        }

        let snapJSON = """
        {
          "type": "stream_snapshot",
          "chatJid": "web:w1#agent:s2",
          "runId": "r-7",
          "snapshot": {
            "partialText": "正在输出",
            "thinkingText": "**思考中**\\n先分析日志",
            "thinkingDurationMs": 2300,
            "isThinking": true,
            "awaitingModel": false,
            "activeTools": [
              {"toolUseId": "t1", "toolName": "Bash", "toolInputSummary": "git status", "isNested": false}
            ],
            "progress": [{"text": "执行步骤 1"}]
          }
        }
        """
        if case let .streamSnapshot(chatJid, runId, snap) = HappyClawWebSocketClient.parseFrame(snapJSON) {
            #expect(chatJid == "web:w1#agent:s2")
            #expect(runId == "r-7")
            #expect(snap.partialText == "正在输出")
            #expect(snap.thinkingText.contains("思考中"))
            #expect(snap.isThinking == true)
            #expect(snap.activeTools.count == 1)
            #expect(snap.progress == ["执行步骤 1"])
        } else {
            Issue.record("Expected streamSnapshot")
        }

        let followUpJSON = """
        {
          "type": "follow_up_update",
          "chatJid": "web:w1#agent:s2",
          "items": [
            {
              "id": "fu-1",
              "chat_jid": "web:w1#agent:s2",
              "sender_name": "Cosine",
              "content": "接着帮我检查键盘吸附",
              "timestamp": "2026-12-06T01:02:00Z",
              "delivery_status": "queued",
              "delivery_mode": "queue",
              "queue_position": 1
            }
          ],
          "transition": {
            "id": "fu-1",
            "delivery_status": "queued",
            "delivery_run_id": "run-1",
            "delivery_updated_at": "2026-12-06T01:02:00Z"
          }
        }
        """
        if case let .followUpUpdate(chatJid, items, transition) = HappyClawWebSocketClient.parseFrame(followUpJSON) {
            #expect(chatJid == "web:w1#agent:s2")
            #expect(items.count == 1)
            #expect(items[0].id == "fu-1")
            #expect(items[0].deliveryStatus == "queued")
            #expect(transition?.deliveryStatus == "queued")
        } else {
            Issue.record("Expected followUpUpdate")
        }
    }

    @Test("Handshakes immediately closed without frames keep exponential backoff")
    func shortLivedConnectionsEscalateBackoff() async {
        let script = MockWebSocketScript(attempts: Array(repeating:
            .init(openError: nil, messages: [], receiveError: URLError(.networkConnectionLost)), count: 8))
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig",
            transportFactory: { ScriptedTransport(request: $0, script: script) },
            sleepHandler: { await script.recordBackoff($0) }
        )
        let stream = await client.events()
        var failures = 0
        for await event in stream {
            if case .disconnected = event {
                failures += 1
                if failures == 7 {
                    await client.disconnect()
                    break
                }
            }
        }
        let backoffs = await script.recordedBackoffs
        #expect(Array(backoffs.prefix(6)) == [1, 2, 4, 8, 16, 16])
    }

    @Test("resume() during a 16 s backoff connects now and restarts the backoff at 1 s")
    func resumeCutsBackoffAndResetsIt() async throws {
        let script = MockWebSocketScript(attempts: [])
        let gate = BackoffGate()
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig",
            transportFactory: { ScriptedTransport(request: $0, script: script) },
            sleepHandler: { await gate.sleep($0) }
        )
        let stream = await client.events()
        var events = stream.makeAsyncIterator()
        var delays = gate.delays.makeAsyncIterator()
        var seen: [UInt64] = []
        // Every open fails, so the backoff grows 1, 2, 4, 8, 16.
        for _ in 0..<5 {
            _ = await events.next()
            seen.append(try #require(await delays.next()))
            if seen.count < 5 { gate.resume() }
        }
        #expect(seen == [1, 2, 4, 8, 16])
        #expect(await script.recordedRequests.count == 5)

        // Woken out of the 16 s sleep without the gate opening: the next attempt runs now.
        await client.resume()
        _ = await events.next()
        // The next backoff only starts after the new attempt has run, so wait for it before counting.
        #expect(await delays.next() == 1)
        #expect(await script.recordedRequests.count == 6)
        await client.disconnect()
        gate.resume()
    }

    @Test("resume() during a handshake leaves it alone")
    func resumeDuringHandshakeIsIgnored() async {
        let opening = HandshakeGate()
        let script = MockWebSocketScript(attempts: [
            .init(openError: nil, messages: [], receiveError: nil),
        ])
        let closes = TransportCloseCounter()
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig",
            transportFactory: {
                HeldTransport(inner: ScriptedTransport(request: $0, script: script, closeCounter: closes), gate: opening)
            },
            sleepHandler: { await script.recordBackoff($0) }
        )
        let stream = await client.events()
        var events = stream.makeAsyncIterator()
        await opening.waitUntilOpening()
        for _ in 0..<3 { await client.resume() }
        opening.release()
        guard case .connected = await events.next() else {
            Issue.record("expected the held handshake to finish")
            return
        }
        #expect(closes.value == 0)
        #expect(await script.recordedRequests.count == 1)
        await client.disconnect()
    }

    @Test("resume() on an open socket cycles it without a backoff, every time it is called")
    func resumeCyclesOpenSocket() async {
        let script = MockWebSocketScript(attempts: [
            .init(openError: nil, messages: [], receiveError: nil),
            .init(openError: nil, messages: [], receiveError: nil),
            .init(openError: nil, messages: [], receiveError: nil),
        ])
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig",
            transportFactory: { ScriptedTransport(request: $0, script: script) },
            sleepHandler: { await script.recordBackoff($0) }
        )
        let stream = await client.events()
        var connections = 0
        for await event in stream {
            guard case .connected = event else { continue }
            connections += 1
            if connections < 3 {
                // No client-side throttle any more: callers debounce (HCReconnectPlan).
                await client.resume()
            } else {
                await client.disconnect()
                break
            }
        }
        #expect(connections == 3)
        #expect(await script.recordedBackoffs.isEmpty)
    }

    @Test(".connected reports resuming exactly when afterSeq was sent; invalidation drops it")
    func connectedResumingFlagAndInvalidation() async {
        let lost = URLError(.networkConnectionLost)
        let frame = #"{"type":"run_started","chatJid":"web:w1#agent:s1","runId":"r1","seq":12}"#
        let script = MockWebSocketScript(attempts: [
            .init(openError: nil, messages: [.text(frame)], receiveError: lost),
            .init(openError: nil, messages: [], receiveError: nil),
            .init(openError: nil, messages: [], receiveError: nil),
        ])
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig",
            transportFactory: { ScriptedTransport(request: $0, script: script) },
            sleepHandler: { await script.recordBackoff($0) }
        )
        let stream = await client.events()
        var flags: [Bool] = []
        for await event in stream {
            guard case let .connected(resuming) = event else { continue }
            flags.append(resuming)
            if flags.count == 2 {
                // The app dropped a frame it could not apply: the next connect is fresh.
                await client.invalidateResumeCursor()
                await client.resume()
            } else if flags.count == 3 {
                await client.disconnect()
                break
            }
        }
        #expect(flags == [false, true, false])
        let urls = await script.recordedRequests.map { $0.url?.absoluteString }
        #expect(urls == [
            "wss://claw.example.com/ws?resume=1",
            "wss://claw.example.com/ws?resume=1&afterSeq=12",
            "wss://claw.example.com/ws?resume=1",
        ])
    }

    @Test("A changed streamId is a gap; a missing streamId keeps the last one")
    func streamIdChangeIsGap() {
        let a = #"{"type":"ws_resume_ack","afterSeq":40,"latestSeq":45,"replayed":5,"gap":false,"streamId":"A"}"#
        let b = #"{"type":"ws_resume_ack","afterSeq":45,"latestSeq":50,"replayed":5,"gap":false,"streamId":"B"}"#
        let none = #"{"type":"ws_resume_ack","afterSeq":45,"latestSeq":50,"replayed":5,"gap":false}"#
        let empty = #"{"type":"ws_resume_ack","afterSeq":45,"latestSeq":50,"replayed":5,"gap":false,"streamId":""}"#
        let frame = #"{"type":"run_started","chatJid":"web:w1#agent:s1","runId":"r1","seq":46}"#

        func step(_ current: Int, _ stream: String?, _ raw: String) -> String {
            let next = HappyClawWebSocketClient.advanceCursor(current, streamId: stream, with: raw)
            return "\(next.seq)/\(next.regressed)/\(next.streamId ?? "-")"
        }
        // First stream id ever seen: nothing to compare against.
        #expect(step(40, nil, a) == "45/false/A")
        #expect(step(45, "A", a) == "45/false/A")
        #expect(step(45, "A", b) == "50/true/B")
        // Older server (or field dropped): tolerated, the last id is kept.
        #expect(step(45, "A", none) == "50/false/A")
        #expect(step(45, "A", empty) == "50/false/A")
        // Live frames never touch the stream id.
        #expect(step(45, "A", frame) == "46/false/A")
    }

    @Test("A resume ack from a new stream surfaces as a gap even when the server says gap:false")
    func streamChangeSurfacesAsGap() async {
        let lost = URLError(.networkConnectionLost)
        let script = MockWebSocketScript(attempts: [
            .init(openError: nil, messages: [
                .text(#"{"type":"ws_resume_ack","afterSeq":0,"latestSeq":5,"replayed":0,"gap":false,"streamId":"A"}"#),
                .text(#"{"type":"run_started","chatJid":"web:w1#agent:s1","runId":"r1","seq":6}"#),
            ], receiveError: lost),
            .init(openError: nil, messages: [
                .text(#"{"type":"ws_resume_ack","afterSeq":6,"latestSeq":9,"replayed":3,"gap":false,"streamId":"B"}"#),
            ], receiveError: nil),
        ])
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig",
            transportFactory: { ScriptedTransport(request: $0, script: script) },
            sleepHandler: { await script.recordBackoff($0) }
        )
        let stream = await client.events()
        var gaps: [Bool] = []
        for await event in stream {
            if case let .resumed(_, gap) = event {
                gaps.append(gap)
                if gaps.count == 2 {
                    await client.disconnect()
                    break
                }
            }
        }
        #expect(gaps == [false, true])
    }

    @Test("forceReconnect (legacy wrapper) cycles immediately without waiting for backoff sleep")
    func forceReconnectSkipsBackoff() async {
        let script = MockWebSocketScript(attempts: [
            .init(openError: nil, messages: [], receiveError: nil),
            .init(openError: nil, messages: [], receiveError: nil),
        ])
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { req in ScriptedTransport(request: req, script: script) },
            sleepHandler: { seconds in await script.recordBackoff(seconds) }
        )

        let stream = await client.events()
        var connectedCount = 0
        for await event in stream {
            if case .connected = event {
                connectedCount += 1
                if connectedCount == 1 {
                    await client.forceReconnect()
                } else if connectedCount == 2 {
                    await client.disconnect()
                    break
                }
            }
        }

        let backoffs = await script.recordedBackoffs
        #expect(connectedCount == 2)
        #expect(backoffs.isEmpty)
    }

    @Test("Fault-tolerant ChatMessage and new_message frame decoding never drops replies with sparse or evolving metadata")
    func newMessageDecodesSparseAndUnknownMetadataWithoutDropping() throws {
        // 1. Missing sender / sender_name / timestamp + malformed steps & workflow_runs payload
        let rawFrame = """
        {
          "type": "new_message",
          "chatJid": "web:home",
          "agentId": "sess-1",
          "message": {
            "id": "msg-sparse-1",
            "chat_jid": "web:home#agent:sess-1",
            "content": "服务端已完成处理。",
            "is_from_me": 1,
            "source_kind": "proactive_sdk_fallback",
            "steps": "unexpected-non-array",
            "workflow_runs": [
              { "taskId": "wf-1", "status": "completed", "phases": [{ "index": 0 }], "agents": [{ "index": 0, "state": "done" }] }
            ]
          }
        }
        """
        let event = try #require(HappyClawWebSocketClient.parseFrame(rawFrame))
        guard case let .newMessage(chatJid, msg) = event else {
            Issue.record("Expected .newMessage event, got \(event)")
            return
        }
        #expect(chatJid == "web:home#agent:sess-1")
        #expect(msg.id == "msg-sparse-1")
        #expect(msg.content == "服务端已完成处理。")
        #expect(msg.isFromMe == true)
        #expect(msg.sender == "")
        #expect(msg.senderName == "")
        #expect(msg.sourceKind == "proactive_sdk_fallback")
        #expect(msg.steps == nil)
        #expect(msg.workflowRuns?.count == 1)
        #expect(msg.workflowRuns?.first?.taskId == "wf-1")
        #expect(msg.workflowRuns?.first?.summary == "")
        #expect(msg.workflowRuns?.first?.phases.first?.title == "")
        #expect(msg.workflowRuns?.first?.agents.first?.label == "")

        // 2. Malformed workflow_runs type (object instead of array) degrades to nil without dropping the message
        let rawMalformedWorkflow = """
        {
          "type": "new_message",
          "chatJid": "web:home#agent:sess-1",
          "message": {
            "id": "msg-sparse-2",
            "content": "另一条回复",
            "is_from_me": true,
            "workflow_runs": { "unexpected": true }
          }
        }
        """
        let event2 = try #require(HappyClawWebSocketClient.parseFrame(rawMalformedWorkflow))
        guard case let .newMessage(_, msg2) = event2 else {
            Issue.record("Expected .newMessage event2, got \(event2)")
            return
        }
        #expect(msg2.id == "msg-sparse-2")
        #expect(msg2.content == "另一条回复")
        #expect(msg2.workflowRuns == nil)
    }

    @Test("ws_resume_ack below the client cursor rewinds it (server restarted)")
    func resumeAckRewindsCursor() {
        let ack3 = #"{"type":"ws_resume_ack","afterSeq":40,"latestSeq":3,"replayed":0,"gap":false}"#
        let ack0 = #"{"type":"ws_resume_ack","afterSeq":40,"latestSeq":0,"replayed":0,"gap":true}"#
        let ack50 = #"{"type":"ws_resume_ack","afterSeq":40,"latestSeq":50,"replayed":10,"gap":false}"#
        let ackSame = #"{"type":"ws_resume_ack","afterSeq":40,"latestSeq":40,"replayed":0,"gap":false}"#
        let frame41 = #"{"type":"run_started","chatJid":"web:w1#agent:s1","runId":"r1","seq":41}"#
        let frame7 = #"{"type":"run_started","chatJid":"web:w1#agent:s1","runId":"r1","seq":7}"#

        func cursor(_ current: Int, _ raw: String) -> String {
            let next = HappyClawWebSocketClient.advanceCursor(current, with: raw)
            return "\(next.seq)/\(next.regressed)"
        }
        #expect(cursor(40, ack3) == "3/true")
        #expect(cursor(40, ack0) == "0/true")
        #expect(cursor(40, ack50) == "50/false")
        #expect(cursor(40, ackSame) == "40/false")
        #expect(cursor(0, ack0) == "0/false")
        // Live frames only ever move the cursor forward; only the ack may rewind it.
        #expect(cursor(40, frame41) == "41/false")
        #expect(cursor(40, frame7) == "40/false")
        #expect(cursor(40, "not json") == "40/false")
    }

    @Test("A resume connect sends the last ack's streamId with afterSeq; invalidation drops both")
    func resumeURLCarriesStreamId() async {
        let lost = URLError(.networkConnectionLost)
        let script = MockWebSocketScript(attempts: [
            // The first ack alone supplies both the cursor and stream for reconnect.
            .init(openError: nil, messages: [
                .text(#"{"type":"ws_resume_ack","afterSeq":6,"latestSeq":6,"replayed":0,"gap":false,"streamId":"s-1"}"#),
            ], receiveError: lost),
            // Resume: replayed frame first, the ack after it (no streamId: an older server).
            .init(openError: nil, messages: [
                .text(#"{"type":"run_started","chatJid":"web:w1#agent:s1","runId":"r2","seq":7}"#),
                .text(#"{"type":"ws_resume_ack","afterSeq":6,"latestSeq":7,"replayed":1,"gap":false}"#),
            ], receiveError: lost),
            .init(openError: nil, messages: [], receiveError: nil),
            .init(openError: nil, messages: [], receiveError: nil),
        ])
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig",
            transportFactory: { ScriptedTransport(request: $0, script: script) },
            sleepHandler: { await script.recordBackoff($0) }
        )
        let stream = await client.events()
        var connected = 0
        for await event in stream {
            guard case .connected = event else { continue }
            connected += 1
            if connected == 3 {
                await client.invalidateResumeCursor()
                await client.resume()
            } else if connected == 4 {
                await client.disconnect()
                break
            }
        }
        let urls = await script.recordedRequests.map { $0.url?.absoluteString }
        #expect(urls == [
            "wss://claw.example.com/ws?resume=1",
            "wss://claw.example.com/ws?resume=1&afterSeq=6&streamId=s-1",
            // An ack without a streamId keeps the last one.
            "wss://claw.example.com/ws?resume=1&afterSeq=7&streamId=s-1",
            "wss://claw.example.com/ws?resume=1",
        ])
    }

    @Test("Reconnects after a server restart resume from the new sequence instead of the stale cursor")
    func reconnectAfterServerRestartUsesNewSequence() async {
        let lost = URLError(.networkConnectionLost)
        let script = MockWebSocketScript(attempts: [
            .init(
                openError: nil,
                messages: [.text(#"{"type":"run_started","chatJid":"web:w1#agent:s1","runId":"r1","seq":40}"#)],
                receiveError: lost
            ),
            // Server restarted: its per-user sequence is back at 3.
            .init(
                openError: nil,
                messages: [
                    .text(#"{"type":"ws_resume_ack","afterSeq":40,"latestSeq":3,"replayed":0,"gap":false}"#),
                    .text(#"{"type":"run_started","chatJid":"web:w1#agent:s1","runId":"r2","seq":4}"#),
                ],
                receiveError: lost
            ),
            // Restarted again before any frame for this user: no buffer, latestSeq 0.
            .init(
                openError: nil,
                messages: [.text(#"{"type":"ws_resume_ack","afterSeq":4,"latestSeq":0,"replayed":0,"gap":true}"#)],
                receiveError: lost
            ),
            .init(openError: nil, messages: [], receiveError: nil),
        ])
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { ScriptedTransport(request: $0, script: script) },
            sleepHandler: { await script.recordBackoff($0) }
        )

        let stream = await client.events()
        var connected = 0
        var resumeGaps: [Bool] = []
        for await event in stream {
            switch event {
            case .connected:
                connected += 1
                if connected == 4 {
                    await client.disconnect()
                }
            case let .resumed(_, gap):
                resumeGaps.append(gap)
            default:
                break
            }
            if connected == 4 { break }
        }

        let urls = await script.recordedRequests.map { $0.url?.absoluteString }
        #expect(urls == [
            "wss://claw.example.com/ws?resume=1",
            "wss://claw.example.com/ws?resume=1&afterSeq=40",
            "wss://claw.example.com/ws?resume=1&afterSeq=4",
            "wss://claw.example.com/ws?resume=1",
        ])
        // A rewind always means frames from before the restart are gone, so it reports a gap
        // even when the server itself says `gap: false`.
        #expect(resumeGaps == [true, true])
    }

    @Test("probeOrResume keeps a live socket open when ping succeeds and cycles immediately when ping fails")
    func probeOrResumePreservesHealthySocketAndCyclesDeadSocket() async {
        final class ProbeableTransport: EventTransportConnection, @unchecked Sendable {
            private let state = TransportState()
            private let probeHandler: @Sendable () async throws -> Void
            private let onClose: @Sendable () -> Void
            let pingCount = Mutex<Int>(0)

            init(probeHandler: @escaping @Sendable () async throws -> Void, onClose: @escaping @Sendable () -> Void) {
                self.probeHandler = probeHandler
                self.onClose = onClose
            }

            func open() async throws {}
            func receive() async throws -> EventTransportFrame { try await state.nextMessage() }
            func probePing(timeout: Duration) async throws {
                pingCount.withLock { $0 += 1 }
                try await probeHandler()
            }
            func close() {
                onClose()
                Task { await state.close() }
            }
        }

        let attemptCounter = Mutex<Int>(0)
        let closeCounter = TransportCloseCounter()
        let firstPingFail = Mutex<Bool>(false)

        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { _ in
                attemptCounter.withLock { $0 += 1 }
                return ProbeableTransport(
                    probeHandler: {
                        if firstPingFail.withLock({ $0 }) {
                            throw URLError(.timedOut)
                        }
                    },
                    onClose: { closeCounter.record() }
                )
            },
            sleepHandler: { _ in }
        )

        let stream = await client.events()
        var iterator = stream.makeAsyncIterator()

        // 1. Initial connection establishes.
        let first = await iterator.next()
        guard case .connected = first else {
            Issue.record("Expected initial .connected")
            await client.disconnect()
            return
        }

        // 2. Foreground probe with healthy pong: MUST NOT close or reconnect, returns true.
        let stayedAlive = await client.probeOrResume(timeout: .milliseconds(200))
        #expect(stayedAlive == true)
        #expect(attemptCounter.withLock { $0 } == 1)
        #expect(closeCounter.value == 0)

        // 3. Foreground probe when socket is half-open (ping times out): MUST cycle immediately, returns false.
        firstPingFail.withLock { $0 = true }
        let afterTimeout = await client.probeOrResume(timeout: .milliseconds(200))
        #expect(afterTimeout == false)

        var sawDisconnected = false
        var sawReconnected = false
        while let ev = await iterator.next() {
            if case .disconnected = ev { sawDisconnected = true }
            if case .connected = ev { sawReconnected = true; break }
        }
        #expect(sawDisconnected)
        #expect(sawReconnected)
        #expect(attemptCounter.withLock { $0 } == 2)
        await client.disconnect()
    }

    @Test("Cancelled or stale-transport probeOrResume never tears down or poisons the active socket")
    func probeOrResumeCancellationAndStaleTransportSafety() async {
        final class ControlledProbeTransport: EventTransportConnection, @unchecked Sendable {
            private let state = TransportState()
            private let id: Int
            private let onClose: @Sendable (Int) -> Void
            private let probeBlock: @Sendable (Int) async throws -> Void

            init(id: Int, onClose: @escaping @Sendable (Int) -> Void, probeBlock: @escaping @Sendable (Int) async throws -> Void) {
                self.id = id
                self.onClose = onClose
                self.probeBlock = probeBlock
            }

            func open() async throws {}
            func receive() async throws -> EventTransportFrame { try await state.nextMessage() }
            func probePing(timeout: Duration) async throws { try await probeBlock(id) }
            func close() {
                onClose(id)
                Task { await state.close() }
            }
        }

        let created = Mutex<Int>(0)
        let closedIDs = Mutex<[Int]>([])
        let gate = Mutex<CheckedContinuation<Void, any Error>?>(nil)
        let (probeStartedStream, probeStartedCont) = AsyncStream<Void>.makeStream()
        var probeStartedIter = probeStartedStream.makeAsyncIterator()

        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { _ in
                let id = created.withLock { $0 += 1; return $0 }
                return ControlledProbeTransport(
                    id: id,
                    onClose: { closedID in closedIDs.withLock { $0.append(closedID) } },
                    probeBlock: { tid in
                        if tid == 1 {
                            try await withTaskCancellationHandler {
                                try await withCheckedThrowingContinuation { cont in
                                    gate.withLock { $0 = cont }
                                    probeStartedCont.yield(())
                                }
                            } onCancel: {
                                gate.withLock { let c = $0; $0 = nil; return c }?.resume(throwing: CancellationError())
                            }
                        }
                    }
                )
            },
            sleepHandler: { _ in }
        )

        let stream = await client.events()
        var iterator = stream.makeAsyncIterator()
        guard case .connected = await iterator.next() else {
            Issue.record("Expected initial .connected")
            await client.disconnect()
            return
        }

        // 1. Cancelling a probe mid-flight must NOT close transport #1.
        let cancelledProbe = Task { await client.probeOrResume(timeout: .seconds(5)) }
        _ = await probeStartedIter.next()
        cancelledProbe.cancel()
        #expect(await cancelledProbe.value == false)
        #expect(closedIDs.withLock { $0 }.isEmpty)

        // 2. Stale transport #1 probe failing AFTER transport #2 has connected must NOT poison transport #2.
        let staleProbe = Task { await client.probeOrResume(timeout: .seconds(5)) }
        _ = await probeStartedIter.next()
        // Cycle transport #1 -> transport #2 comes online under the same connectionGeneration.
        await client.resume()
        while let ev = await iterator.next() {
            if case .connected = ev { break }
        }
        #expect(created.withLock { $0 } == 2)
        // Now fail the old transport #1's suspended probe with a non-cancellation URLError.
        gate.withLock { let c = $0; $0 = nil; return c }?.resume(throwing: URLError(.cancelled))
        #expect(await staleProbe.value == false)

        // Transport #2 must still be connected and responsive to explicit `resume()` -> transport #3.
        #expect(!closedIDs.withLock { $0 }.contains(2))
        await client.resume()
        while let ev = await iterator.next() {
            if case .connected = ev { break }
        }
        #expect(created.withLock { $0 } == 3)
        await client.disconnect()
    }

    @Test("Unrecognized sequenced WS frames emit cursor-advancing placeholders on frames() while malformed durable frames stay gaps")
    func unrecognizedSequencedFramesAdvanceCursorWithoutFakingDurableFrames() async throws {
        let script = MockWebSocketScript(attempts: [
            .init(openError: nil, messages: [
                .text(#"{"type":"run_started","chatJid":"web:w1#agent:s1","run_id":"r1","seq":1}"#),
                .text(#"{"type":"future_server_telemetry","chatJid":"web:w1#agent:s1","seq":2}"#),
                .text(#"{"type":"new_message","seq":3}"#), // malformed durable frame must NOT silently advance
                .text(#"{"type":"message_trace","chatJid":"web:w1#agent:s1","seq":4}"#), // malformed persistent frame stays gap
                .text(#"{"type":"stream_event","chatJid":"web:w1#agent:s1","event":{"eventType":"text_delta","text":"hi","runId":"r1"},"seq":5}"#),
                .text(#"{"type":"run_finished","chatJid":"web:w1#agent:s1","run_id":"r1","seq":6}"#),
            ], receiveError: nil),
        ])
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig",
            transportFactory: { ScriptedTransport(request: $0, script: script) },
            sleepHandler: { await script.recordBackoff($0) }
        )

        let stream = await client.frames()
        var received: [HappyClawSocketFrame] = []
        for await frame in stream {
            if frame.seq != nil { received.append(frame) }
            if case .runFinished = frame.event {
                await client.disconnect()
                break
            }
        }
        #expect(received.map(\.seq) == [1, 2, 5, 6])
        if case let .runStarted(_, runId) = received[0].event {
            #expect(runId == "r1")
        } else {
            Issue.record("Expected .runStarted at seq 1, got \(received[0].event)")
        }
        if case let .ignoredSequencedFrame(type) = received[1].event {
            #expect(type == "future_server_telemetry")
        } else {
            Issue.record("Expected .ignoredSequencedFrame at seq 2, got \(received[1].event)")
        }
        if case let .streamEvent(_, payload) = received[2].event {
            #expect(payload.runId == "r1")
        } else {
            Issue.record("Expected .streamEvent at seq 5, got \(received[2].event)")
        }
        if case let .runFinished(_, runId) = received[3].event {
            #expect(runId == "r1")
        } else {
            Issue.record("Expected .runFinished at seq 6, got \(received[3].event)")
        }

        // Legacy events() stream filters out cursor-only placeholders.
        let script2 = MockWebSocketScript(attempts: [
            .init(openError: nil, messages: [
                .text(#"{"type":"future_server_telemetry","seq":10}"#),
                .text(#"{"type":"run_finished","chatJid":"web:w1#agent:s1","runId":"r1","seq":11}"#),
            ], receiveError: nil),
        ])
        let client2 = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig",
            transportFactory: { ScriptedTransport(request: $0, script: script2) },
            sleepHandler: { await script2.recordBackoff($0) }
        )
        var events: [HappyClawSocketEvent] = []
        for await ev in await client2.events() {
            if case .connected = ev { continue }
            events.append(ev)
            if case .runFinished = ev {
                await client2.disconnect()
                break
            }
        }
        #expect(events.count == 1)

        // Nested subagent stream_event without outer runId must NOT inherit inner event.runId as main runId.
        let nestedRaw = #"{"type":"stream_event","chatJid":"web:w1#agent:s1","event":{"eventType":"text_delta","text":"child","isNested":true,"parentToolUseId":"tu-child","runId":"sub-run-99"}}"#
        if case let .streamEvent(_, payload) = HappyClawWebSocketClient.parseFrame(nestedRaw) {
            #expect(payload.isNested == true)
            #expect(payload.parentToolUseId == "tu-child")
            #expect(payload.runId == nil)
        } else {
            Issue.record("Expected .streamEvent for nested frame")
        }
    }
}
