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

private final class ScriptedTransport: WebSocketTransport {
    private let request: URLRequest
    private let script: MockWebSocketScript
    private let state = TransportState()

    init(request: URLRequest, script: MockWebSocketScript) {
        self.request = request
        self.script = script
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
        if case let .agentError(chatJid, message) = HappyClawWebSocketClient.parseFrame(errorJSON) {
            #expect(chatJid == "web:w1#agent:s1")
            #expect(message == "rate limited")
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

    @Test("Successful handshake emits connected, delivers frames, and resets backoff")
    func successfulHandshakeResetsBackoff() async {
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
        #expect(backoffs == [1, 2, 1])
        #expect(requests.first?.url?.absoluteString == "wss://claw.example.com/ws")
        #expect(requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer tok.sig")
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
}
