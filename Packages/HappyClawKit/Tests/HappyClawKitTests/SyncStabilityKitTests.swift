import Foundation
@testable import HappyClawKit
import os
import Testing

private actor DeferredCursorScript {
    struct Attempt: Sendable {
        let messages: [EventTransportFrame]
        let receiveError: (any Error)?
    }

    private var attempts: [Attempt]
    private var nextIndex = 0
    private(set) var recordedRequests: [URLRequest] = []

    init(attempts: [Attempt]) {
        self.attempts = attempts
    }

    func nextAttempt(for request: URLRequest) -> Attempt {
        recordedRequests.append(request)
        guard nextIndex < attempts.count else {
            return Attempt(messages: [], receiveError: nil)
        }
        let attempt = attempts[nextIndex]
        nextIndex += 1
        return attempt
    }
}

private final class DeferredCursorTransport: EventTransportConnection, @unchecked Sendable {
    private let request: URLRequest
    private let script: DeferredCursorScript
    private let lock = NSLock()
    private var attempt: DeferredCursorScript.Attempt?
    private var messageIndex = 0
    private var closed = false
    private var pendingReceive: CheckedContinuation<EventTransportFrame, any Error>?

    var closeCode: Int? { nil }

    init(request: URLRequest, script: DeferredCursorScript) {
        self.request = request
        self.script = script
    }

    func open() async throws {
        let next = await script.nextAttempt(for: request)
        lock.withLock { attempt = next }
    }

    func receive() async throws -> EventTransportFrame {
        enum Action {
            case message(EventTransportFrame)
            case fail(any Error)
            case wait
        }
        let action: Action = lock.withLock {
            if closed { return .fail(URLError(.cancelled)) }
            guard let attempt else { return .fail(URLError(.networkConnectionLost)) }
            if messageIndex < attempt.messages.count {
                let msg = attempt.messages[messageIndex]
                messageIndex += 1
                return .message(msg)
            }
            if let err = attempt.receiveError { return .fail(err) }
            return .wait
        }
        switch action {
        case let .message(frame): return frame
        case let .fail(err): throw err
        case .wait:
            return try await withCheckedThrowingContinuation { cont in
                let shouldFail = lock.withLock { () -> Bool in
                    if closed { return true }
                    pendingReceive = cont
                    return false
                }
                if shouldFail { cont.resume(throwing: URLError(.cancelled)) }
            }
        }
    }

    func sendText(_ text: String) async throws {}
    func sendPing() async throws {}
    func probePing(timeout: Duration) async throws {}

    func close() {
        let cont: CheckedContinuation<EventTransportFrame, any Error>? = lock.withLock {
            closed = true
            let pending = pendingReceive
            pendingReceive = nil
            return pending
        }
        cont?.resume(throwing: URLError(.cancelled))
    }
}

private final class GateableSendTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var postCount = 0
    private let firstAttemptFailed: @Sendable () -> Void

    init(onFirstAttemptFailed: @escaping @Sendable () -> Void) {
        self.firstAttemptFailed = onFirstAttemptFailed
    }

    var recordedPostCount: Int { lock.withLock { postCount } }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let attempt = lock.withLock { () -> Int in
            postCount += 1
            return postCount
        }
        if attempt == 1 {
            firstAttemptFailed()
            throw URLError(.networkConnectionLost)
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil
        )!
        return (Data(#"{"messageId":"m1"}"#.utf8), response)
    }
}

@Suite("Sync stability kit regressions (FLP-489)")
struct SyncStabilityKitTests {
    @Test("D4-03: agent_error frame parses camelCase runId, snake_case run_id, and nil")
    func agentErrorFrameParsesRunIdCamelAndSnakeCase() {
        let camel = #"{"type":"agent_error","chatJid":"web:w1#agent:s1","error":"failed","runId":"run-camel"}"#
        if case let .agentError(jid, message, runId) = HappyClawWebSocketClient.parseFrame(camel) {
            #expect(jid == "web:w1#agent:s1")
            #expect(message == "failed")
            #expect(runId == "run-camel")
        } else {
            Issue.record("Expected agentError with camelCase runId")
        }

        let snake = #"{"type":"agent_error","chatJid":"web:w1#agent:s1","message":"boom","run_id":"run-snake"}"#
        if case let .agentError(jid, message, runId) = HappyClawWebSocketClient.parseFrame(snake) {
            #expect(jid == "web:w1#agent:s1")
            #expect(message == "boom")
            #expect(runId == "run-snake")
        } else {
            Issue.record("Expected agentError with snake_case run_id")
        }

        let untagged = #"{"type":"agent_error","chatJid":"web:w1#agent:s1","error":"legacy"}"#
        if case let .agentError(jid, message, runId) = HappyClawWebSocketClient.parseFrame(untagged) {
            #expect(jid == "web:w1#agent:s1")
            #expect(message == "legacy")
            #expect(runId == nil)
        } else {
            Issue.record("Expected untagged agentError")
        }
    }

    @Test("D4-02: deferred resume cursor advances only on consumer ack and never skips unpersisted frames")
    func deferredResumeCursorAdvancesOnlyOnConsumerAckAndInvalidationResetsAfterSeq() async {
        let lost = URLError(.networkConnectionLost)
        let ack100 = #"{"type":"ws_resume_ack","afterSeq":0,"latestSeq":100,"replayed":0,"gap":false,"streamId":"s-A"}"#
        let msg101 = #"{"type":"new_message","chatJid":"web:w1#agent:s1","seq":101,"message":{"id":"m101","chat_jid":"web:w1#agent:s1","sender":"u","sender_name":"U","content":"hi","timestamp":"2026-12-09T10:00:00Z","is_from_me":false}}"#
        let script = DeferredCursorScript(attempts: [
            // Connection 1 delivers ack 100 and frame 101 then drops; consumer acknowledges 100
            // ONLY and simulates SQLite failure on 101 (never acks 101).
            .init(messages: [.text(ack100), .text(msg101)], receiveError: lost),
            // Connection 2 must reconnect with afterSeq=100 (NOT 101!).
            .init(messages: [.text(msg101)], receiveError: nil),
            // Connection 3 after invalidateResumeCursor() must omit afterSeq altogether.
            .init(messages: [], receiveError: nil),
        ])
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok",
            transportFactory: { DeferredCursorTransport(request: $0, script: script) },
            sleepHandler: { _ in }
        )

        let stream = await client.frames(deferResumeCursorToConsumer: true)
        var connectCount = 0
        for await frame in stream {
            switch frame.event {
            case .connected:
                connectCount += 1
                if connectCount == 2 {
                    // Verify unacknowledged frame 101 did NOT advance lastReceivedSeq before reconnect.
                    #expect(await client.currentResumeSequence == 100)
                } else if connectCount == 3 {
                    await client.disconnect()
                    break
                }
            case .resumed:
                // Consumer commits ack 100 to SQLite and acknowledges transport cursor.
                await client.acknowledgeCommittedCursor(seq: 100, streamId: "s-A")
            case .newMessage:
                if connectCount == 1 {
                    // Simulate SQLite commit failure on 101: do NOT acknowledge 101.
                    #expect(await client.currentResumeSequence == 100)
                } else if connectCount == 2 {
                    // Simulate invalidation on hard failure before next reconnect.
                    await client.invalidateResumeCursor()
                    await client.resume()
                }
            default:
                break
            }
            if connectCount == 3 { break }
        }

        let urls = await script.recordedRequests.map { $0.url?.absoluteString }
        #expect(urls == [
            "wss://claw.example.com/ws?resume=1",
            "wss://claw.example.com/ws?resume=1&afterSeq=100&streamId=s-A",
            "wss://claw.example.com/ws?resume=1",
        ])
    }

    @Test("D4-08: sendMessage transient retry stops immediately on cancellation or dispatch gate rejection")
    func sendMessageTransientRetryHonorsBeforeDispatchGateAndCancellation() async throws {
        let gateCalls = OSAllocatedUnfairLock(initialState: 0)
        let transport = GateableSendTransport(onFirstAttemptFailed: {})
        let client = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok",
            transport: transport
        )

        do {
            _ = try await client.sendMessage(
                workspaceJid: "web:w1",
                sessionId: "s1",
                content: "hello",
                attachments: [],
                retryTransientErrors: true,
                beforeMessageDispatch: {
                    let call = gateCalls.withLock { count -> Int in
                        count += 1
                        return count
                    }
                    if call >= 2 {
                        throw CancellationError()
                    }
                }
            )
            Issue.record("Expected CancellationError from beforeMessageDispatch on retry")
        } catch is CancellationError {
            // Expected: retry aborted before firing a second POST.
        }

        #expect(transport.recordedPostCount == 1)
        #expect(gateCalls.withLock { $0 } == 2)
    }

    @Test("D4-02: WebSocket cursor acknowledgement generation fence rejects stale out-of-order acks after invalidation")
    func cursorAckGenerationFenceRejectsStaleAckAfterInvalidation() async {
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok"
        )
        await client.acknowledgeCommittedCursor(seq: 50, streamId: "s-A", generation: 1)
        #expect(await client.currentResumeSequence == 50)

        // Newer invalidation at generation 2 resets cursor to 0.
        await client.invalidateResumeCursor(generation: 2)
        #expect(await client.currentResumeSequence == 0)

        // Stale generation 1 ack arriving late must NOT overwrite generation 2 invalidation.
        await client.acknowledgeCommittedCursor(seq: 51, streamId: "s-A", generation: 1)
        #expect(await client.currentResumeSequence == 0)

        // Newer generation 3 ack after recovery succeeds.
        await client.acknowledgeCommittedCursor(seq: 52, streamId: "s-B", generation: 3)
        #expect(await client.currentResumeSequence == 52)
    }

    @Test("D4-02: ordinary unsequenced WebSocket frame does not restore an invalidated resume cursor")
    func ordinaryFrameDoesNotRestoreInvalidatedResumeCursor() async {
        let ack10 = #"{"type":"ws_resume_ack","afterSeq":0,"latestSeq":10,"replayed":0,"gap":false,"streamId":"s-1"}"#
        let unsequenced = #"{"type":"runner_state","chatJid":"web:w1#agent:s1","state":"idle"}"#
        let script = DeferredCursorScript(attempts: [
            .init(messages: [.text(ack10), .text(unsequenced)], receiveError: nil),
        ])
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok",
            transportFactory: { DeferredCursorTransport(request: $0, script: script) },
            sleepHandler: { _ in }
        )
        let stream = await client.frames(deferResumeCursorToConsumer: false)
        var seenRunnerState = false
        for await frame in stream {
            switch frame.event {
            case .resumed:
                #expect(await client.currentResumeSequence == 10)
                await client.invalidateResumeCursor()
                #expect(await client.currentResumeSequence == 0)
            case .runnerState:
                seenRunnerState = true
                // Ordinary unsequenced frame arriving after invalidation must NOT restore cursor to 10!
                #expect(await client.currentResumeSequence == 0)
                await client.disconnect()
            default:
                break
            }
            if seenRunnerState { break }
        }
        #expect(seenRunnerState)
    }
}
