import Foundation
import Testing
@testable import HappyClawKit

/// Client ↔ server contract tests for the `/ws` stream.
///
/// Frames come from `Fixtures/server/ws/*.json`, which mirror what the server
/// (flipped0119/happyclaw, deployed integration branch) sends; `seq`, `afterSeq` and `ws_resume_ack`
/// come from upstream PR riba2534/happyclaw#963 and are not on server main: `safeBroadcast()` appends `seq` from the
/// per-user `WsResumeBuffer`, and the resume handshake answers `afterSeq` with `ws_resume_ack`.
/// The server's seq restarts at 1 after a restart, so `latestSeq` can be 0 or smaller than the
/// client's cursor; the ack's `latestSeq` is authoritative and rewinds the cursor (P2 #31).

// MARK: - Scripted transport (same shape as HappyClawWebSocketTests, kept private per file)

private actor ContractSocketScript {
    struct Attempt: Sendable {
        let messages: [WebSocketRawMessage]
        /// Thrown once the messages are drained; nil keeps the connection open.
        let receiveError: (any Error)?
    }

    private var attempts: [Attempt]
    private(set) var recordedRequests: [URLRequest] = []

    init(attempts: [Attempt]) {
        self.attempts = attempts
    }

    func nextAttempt(for request: URLRequest) -> Attempt? {
        recordedRequests.append(request)
        return attempts.isEmpty ? nil : attempts.removeFirst()
    }
}

private actor ContractTransportState {
    private var messages: [WebSocketRawMessage] = []
    private var receiveError: (any Error)?
    private var closed = false
    private var waitContinuation: CheckedContinuation<Void, any Error>?

    func load(_ attempt: ContractSocketScript.Attempt) {
        messages = attempt.messages
        receiveError = attempt.receiveError
    }

    func nextMessage() async throws -> WebSocketRawMessage {
        if closed { throw CancellationError() }
        if !messages.isEmpty { return messages.removeFirst() }
        if let receiveError { throw receiveError }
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

private final class ContractTransport: WebSocketTransport {
    private let request: URLRequest
    private let script: ContractSocketScript
    private let state = ContractTransportState()

    init(request: URLRequest, script: ContractSocketScript) {
        self.request = request
        self.script = script
    }

    func open() async throws {
        guard let attempt = await script.nextAttempt(for: request) else {
            throw URLError(.cannotConnectToHost)
        }
        await state.load(attempt)
    }

    func receive() async throws -> WebSocketRawMessage {
        try await state.nextMessage()
    }

    func close() {
        Task { await state.close() }
    }
}

// MARK: - Tests

@Suite("Server contract · WebSocket")
struct ServerContractWebSocketTests {
    private static func frame(_ name: String) throws -> String {
        try ServerFixture.text("ws/\(name)")
    }

    /// The captured `new_message` frame with its `seq` replaced, as the server sends it after a restart.
    private static func newMessageFrame(seq: Int) throws -> WebSocketRawMessage {
        let data = try ServerFixture.data("ws/frame.new-message.seq.json")
        guard var object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        object["seq"] = seq
        let encoded = try JSONSerialization.data(withJSONObject: object)
        return .text(String(decoding: encoded, as: UTF8.self))
    }

    private static func afterSeq(_ request: URLRequest) -> String? {
        request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
            .queryItems?.first { $0.name == "afterSeq" }?.value
    }

    /// Runs the client until it has connected `connections` times, returning every
    /// `.resumed` event seen and the handshake requests in order.
    private static func run(
        _ attempts: [ContractSocketScript.Attempt],
        until connections: Int
    ) async -> (resumed: [(replayed: Int, gap: Bool)], requests: [URLRequest]) {
        let script = ContractSocketScript(attempts: attempts)
        let client = HappyClawWebSocketClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transportFactory: { ContractTransport(request: $0, script: script) },
            sleepHandler: { _ in }
        )
        var resumed: [(replayed: Int, gap: Bool)] = []
        var connected = 0
        let stream = await client.events()
        eventLoop: for await event in stream {
            switch event {
            case .connected:
                connected += 1
                if connected == connections {
                    await client.disconnect()
                    break eventLoop
                }
            case let .resumed(replayed, gap):
                resumed.append((replayed, gap))
            default:
                break
            }
        }
        return (resumed, await script.recordedRequests)
    }

    @Test("new_message frame with seq decodes to the session address")
    func newMessageFrameDecodes() throws {
        let raw = try Self.frame("frame.new-message.seq.json")
        #expect(HappyClawWebSocketClient.extractSequence(from: raw) == 120)
        guard case let .newMessage(chatJid, message) = HappyClawWebSocketClient.parseFrame(raw) else {
            Issue.record("expected .newMessage")
            return
        }
        // The server sends the workspace jid plus agentId; the client folds them into the session address.
        #expect(chatJid == "web:ws-a#agent:s1")
        #expect(message.id == "m3")
        #expect(message.isFromMe == true)
        #expect(message.sourceKind == "sdk_final")
        #expect(message.timestamp == "2026-12-01T09:30:00.123Z")
    }

    @Test("ws_resume_ack variants decode to .resumed")
    func resumeAckDecodes() throws {
        func resumed(_ name: String) throws -> (Int, Bool)? {
            guard case let .resumed(replayed, gap) = HappyClawWebSocketClient.parseFrame(try Self.frame(name)) else {
                return nil
            }
            return (replayed, gap)
        }
        let latestZero = try #require(try resumed("ack.latest-zero.json"))
        #expect(latestZero.0 == 0 && latestZero.1 == true)
        let gap = try #require(try resumed("ack.gap.json"))
        #expect(gap.0 == 256 && gap.1 == true)
        let noCursor = try #require(try resumed("ack.no-cursor.json"))
        #expect(noCursor.0 == 0 && noCursor.1 == false)
        #expect(try resumed("ack.behind.json") != nil)

        // The ack's latestSeq is authoritative for the resume cursor: lower than the cursor
        // (server restart) rewinds it and marks a regression; otherwise the cursor adopts it.
        let zero = HappyClawWebSocketClient.advanceCursor(120, with: try Self.frame("ack.latest-zero.json"))
        #expect(zero.seq == 0 && zero.regressed)
        let behind = HappyClawWebSocketClient.advanceCursor(120, with: try Self.frame("ack.behind.json"))
        #expect(behind.seq == 3 && behind.regressed)
        let fresh = HappyClawWebSocketClient.advanceCursor(0, with: try Self.frame("ack.no-cursor.json"))
        #expect(fresh.seq == 57 && !fresh.regressed)
        let frame = HappyClawWebSocketClient.advanceCursor(119, with: try Self.frame("frame.new-message.seq.json"))
        #expect(frame.seq == 120 && !frame.regressed)
    }

    @Test("server restart: cursor follows the new seq after latestSeq 0", .timeLimit(.minutes(1)))
    func cursorAfterServerRestart() async throws {
        let (resumed, requests) = await Self.run([
            // Before the restart: seq 120, then the connection drops.
            .init(messages: [try Self.newMessageFrame(seq: 120)], receiveError: URLError(.networkConnectionLost)),
            // After the restart the buffer is empty: latestSeq 0, gap true; new frames start at seq 1.
            .init(
                messages: [
                    .text(try Self.frame("ack.latest-zero.json")),
                    try Self.newMessageFrame(seq: 1),
                    try Self.newMessageFrame(seq: 2),
                ],
                receiveError: URLError(.networkConnectionLost)
            ),
            .init(messages: [], receiveError: nil),
        ], until: 3)

        #expect(requests.count == 3)
        #expect(requests.first?.url?.scheme == "wss")
        #expect(requests.first?.url?.path == "/ws")
        #expect(requests.first.flatMap(Self.afterSeq) == nil)
        #expect(requests.dropFirst().first.flatMap(Self.afterSeq) == "120")
        #expect(resumed.count == 1 && resumed.first?.gap == true)

        // latestSeq 0 rewinds the cursor, so seq 1 and 2 advance it and the next reconnect asks for 2.
        #expect(requests.last.flatMap(Self.afterSeq) == "2")
    }

    @Test("server restart: latestSeq behind the cursor is a gap and resets the cursor", .timeLimit(.minutes(1)))
    func latestSeqBehindCursor() async throws {
        let (resumed, requests) = await Self.run([
            .init(messages: [try Self.newMessageFrame(seq: 120)], receiveError: URLError(.networkConnectionLost)),
            // The restarted server has already sent 3 frames to other tabs; it answers
            // afterSeq=120 with latestSeq 3, nothing replayed and gap false.
            .init(messages: [.text(try Self.frame("ack.behind.json"))], receiveError: URLError(.networkConnectionLost)),
            .init(messages: [], receiveError: nil),
        ], until: 3)

        #expect(requests.count == 3)
        #expect(requests.dropFirst().first.flatMap(Self.afterSeq) == "120")
        // The server's ack says gap false, but the client reports the restart as a gap
        // and rewinds its cursor to latestSeq.
        #expect(resumed.count == 1 && resumed.first?.gap == true)
        #expect(requests.last.flatMap(Self.afterSeq) == "3")
    }
}
