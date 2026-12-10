import CryptoKit
import Foundation
import Network

/// Lightweight in-process HTTP/1.1 + RFC 6455 WebSocket loopback server for real-network XCUITests.
///
/// Runs inside the UI test runner process on `127.0.0.1:<ephemeralPort>`, sharing the macOS host
/// loopback interface with the iOS Simulator app under test. Drives the real `ServerLoginView` ->
/// `HappyClawAPIClient` -> `HappyClawWebSocketClient` -> `AppStore` -> `ChatFeatureView` pipeline
/// without `--demo`.
///
/// HTTP routing, JID validation, and fixture payloads live in `LoopbackHappyClawUITestRoutes.swift`.
final class LoopbackHappyClawUITestServer: @unchecked Sendable {
    static let workspaceJid = "web:ws-ui-e2e"
    static let secondaryWorkspaceJid = "web:ws-ui-e2e-2"
    static let sessionId = "sess-ui-e2e-1"
    static let secondarySessionId = "sess-ui-e2e-2"
    static let runtimeJid = "\(workspaceJid)#agent:\(sessionId)"
    static let secondaryRuntimeJid = "\(secondaryWorkspaceJid)#agent:\(secondarySessionId)"
    static let expectedUsername = "e2e-tester"
    static let expectedPassword = "e2e-pass-123"
    static let initialAssistantMessage = "历史助手回复 E2E-0"
    static let secondarySessionTitle = "第二工作区对话"
    static let secondaryInitialAssistantMessage = "第二工作区历史回复 E2E-SEC-0"
    static let streamedReplyPrefix = "正在通过真实 WebSocket "
    static let streamedReplySuffix = "验证端到端交互闭环。 [E2E-OK]"
    static var fullStreamedReply: String { streamedReplyPrefix + streamedReplySuffix }

    private static let maxHTTPBodyBytes = 16 * 1024 * 1024

    enum ServerError: Error, CustomStringConvertible {
        case failedToStart(String)
        case timedOutWaitingForPort

        var description: String {
            switch self {
            case let .failedToStart(detail): return "Loopback UI test server failed to start: \(detail)"
            case .timedOutWaitingForPort: return "Timed out waiting for loopback UI test server port"
            }
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "io.happyclaw.uitests.loopback")
    let lock = NSLock()

    private(set) var port: UInt16 = 0
    private var wsClients: [NWConnection] = []
    private var _wsConnectionCount = 0
    var _probeRequestCount = 0
    var _loginRequestCount = 0
    var _sentMessageContents: [String] = []
    private var _handledRequests: [String] = []
    private var _invalidRouteRequests: [String] = []
    private var _unmappedReadRequests: [String] = []
    var nextMessageCounter = 1
    var persistedMessages: [[String: Any]]
    var secondaryPersistedMessages: [[String: Any]]

    var baseURLString: String { "http://127.0.0.1:\(port)" }

    var wsConnectionCount: Int { lock.withLock { _wsConnectionCount } }
    var probeRequestCount: Int { lock.withLock { _probeRequestCount } }
    var loginRequestCount: Int { lock.withLock { _loginRequestCount } }
    var sentMessageContents: [String] { lock.withLock { _sentMessageContents } }
    var handledRequests: [String] { lock.withLock { _handledRequests } }
    /// Hard-failure routes: invalid/unknown JID or session on `/api/groups/...` or
    /// `/api/workspaces/...`, or any unmapped non-GET mutating request.
    var invalidRouteRequests: [String] { lock.withLock { _invalidRouteRequests } }
    /// Soft-signal routes: unmapped read-only GET requests (e.g., newly added bootstrap endpoints)
    /// surfaced in attachments without breaking unrelated Release tests.
    var unmappedReadRequests: [String] { lock.withLock { _unmappedReadRequests } }

    var requestLogSummary: String {
        lock.withLock {
            let handled = _handledRequests.joined(separator: "\n")
            let invalid = _invalidRouteRequests.isEmpty ? "(none)" : _invalidRouteRequests.joined(separator: "\n")
            let unmapped = _unmappedReadRequests.isEmpty ? "(none)" : _unmappedReadRequests.joined(separator: "\n")
            return """
            === Handled Requests (\(_handledRequests.count)) ===
            \(handled)

            === Invalid Route Requests (\(_invalidRouteRequests.count)) ===
            \(invalid)

            === Unmapped Read Requests (\(_unmappedReadRequests.count)) ===
            \(unmapped)
            """
        }
    }

    init() throws {
        self.persistedMessages = [
            [
                "id": "m-ui-e2e-hist-user",
                "chat_jid": Self.runtimeJid,
                "sender": "user-1",
                "sender_name": "E2E Tester",
                "content": "历史用户消息 E2E-0",
                "timestamp": "2026-12-08T00:01:00.000Z",
                "is_from_me": false,
            ],
            [
                "id": "m-ui-e2e-hist-assistant",
                "chat_jid": Self.runtimeJid,
                "sender": "assistant",
                "sender_name": "HappyClaw",
                "content": Self.initialAssistantMessage,
                "timestamp": "2026-12-08T00:01:10.000Z",
                "is_from_me": true,
            ],
        ]
        self.secondaryPersistedMessages = [
            [
                "id": "m-ui-e2e-sec-hist-user",
                "chat_jid": Self.secondaryRuntimeJid,
                "sender": "user-1",
                "sender_name": "E2E Tester",
                "content": "第二工作区历史提问 E2E-SEC-0",
                "timestamp": "2026-12-08T00:02:00.000Z",
                "is_from_me": false,
            ],
            [
                "id": "m-ui-e2e-sec-hist-assistant",
                "chat_jid": Self.secondaryRuntimeJid,
                "sender": "assistant",
                "sender_name": "HappyClaw",
                "content": Self.secondaryInitialAssistantMessage,
                "timestamp": "2026-12-08T00:02:10.000Z",
                "is_from_me": true,
            ],
        ]

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        self.listener = try NWListener(using: params)
    }

    func start() throws {
        let semaphore = DispatchSemaphore(value: 0)
        let stateBox = StartupStateBox()

        listener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        listener.stateUpdateHandler = { [weak listener] state in
            switch state {
            case .ready:
                if let bound = listener?.port?.rawValue, stateBox.resolve(.success(bound)) {
                    semaphore.signal()
                }
            case let .failed(err):
                if stateBox.resolve(.failure(ServerError.failedToStart(String(describing: err)))) {
                    semaphore.signal()
                }
            default:
                break
            }
        }
        listener.start(queue: queue)

        guard semaphore.wait(timeout: .now() + .seconds(5)) == .success else {
            listener.cancel()
            throw ServerError.timedOutWaitingForPort
        }
        switch stateBox.result {
        case let .success(boundPort):
            self.port = boundPort
        case let .failure(error):
            listener.cancel()
            throw error
        case .none:
            listener.cancel()
            throw ServerError.timedOutWaitingForPort
        }
    }

    func stop() {
        listener.cancel()
        let clients = lock.withLock { () -> [NWConnection] in
            let current = wsClients
            wsClients.removeAll()
            return current
        }
        for conn in clients {
            conn.cancel()
        }
    }

    /// Appends a durable assistant message to the primary or secondary session and optionally broadcasts
    /// it over WebSocket, waiting for active WebSocket sends to flush before returning.
    func appendAwayAssistantMessage(
        _ content: String,
        isPrimary: Bool = true,
        broadcastOverWS: Bool = true
    ) {
        let targetRuntimeJid = isPrimary ? Self.runtimeJid : Self.secondaryRuntimeJid
        let targetWorkspaceJid = isPrimary ? Self.workspaceJid : Self.secondaryWorkspaceJid
        let targetSessionId = isPrimary ? Self.sessionId : Self.secondarySessionId
        let msg: [String: Any] = lock.withLock {
            let idx = nextMessageCounter
            nextMessageCounter += 1
            let created: [String: Any] = [
                "id": "m-ui-e2e-away-\(idx)",
                "chat_jid": targetRuntimeJid,
                "sender": "assistant",
                "sender_name": "HappyClaw",
                "content": content,
                "timestamp": String(format: "2026-12-08T02:%02d:00.000Z", min(idx, 59)),
                "is_from_me": true,
            ]
            if isPrimary {
                persistedMessages.append(created)
            } else {
                secondaryPersistedMessages.append(created)
            }
            return created
        }
        if broadcastOverWS {
            broadcastWS([
                "type": "new_message",
                "chatJid": targetWorkspaceJid,
                "agentId": targetSessionId,
                "message": msg,
            ], waitForFlush: true)
        }
    }

    func broadcastWS(_ payload: [String: Any], waitForFlush: Bool = false) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else {
            return
        }
        let frame = Self.makeWSTextFrame(text)
        let clients = lock.withLock { wsClients }
        guard !clients.isEmpty else { return }
        if waitForFlush {
            let group = DispatchGroup()
            for conn in clients {
                group.enter()
                conn.send(content: frame, completion: .contentProcessed { _ in
                    group.leave()
                })
            }
            _ = group.wait(timeout: .now() + .seconds(2))
        } else {
            for conn in clients {
                conn.send(content: frame, completion: .contentProcessed { _ in })
            }
        }
    }

    /// Emits `run_started` -> incremental `text_delta` frames -> `run_finished` + durable `new_message`.
    /// The 150–800 ms delays only simulate realistic incremental streaming cadence; UI test assertions
    /// poll dynamically on rendered content rather than depending on fixed timing.
    func scheduleLiveStreamingReply(runId: String) {
        queue.asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
            self?.broadcastWS([
                "type": "run_started",
                "chatJid": Self.runtimeJid,
                "runId": runId,
            ])
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(300)) { [weak self] in
            self?.broadcastWS([
                "type": "stream_event",
                "chatJid": Self.runtimeJid,
                "event": [
                    "eventType": "text_delta",
                    "text": Self.streamedReplyPrefix,
                ],
            ])
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(550)) { [weak self] in
            self?.broadcastWS([
                "type": "stream_event",
                "chatJid": Self.runtimeJid,
                "event": [
                    "eventType": "text_delta",
                    "text": Self.streamedReplySuffix,
                ],
            ])
        }
        queue.asyncAfter(deadline: .now() + .milliseconds(800)) { [weak self] in
            guard let self else { return }
            let durableReply: [String: Any] = self.lock.withLock {
                let idx = self.nextMessageCounter
                self.nextMessageCounter += 1
                let msg: [String: Any] = [
                    "id": "m-ui-e2e-reply-\(idx)",
                    "chat_jid": Self.runtimeJid,
                    "sender": "assistant",
                    "sender_name": "HappyClaw",
                    "content": Self.fullStreamedReply,
                    "timestamp": String(format: "2026-12-08T01:%02d:30.000Z", min(idx, 59)),
                    "is_from_me": true,
                ]
                self.persistedMessages.append(msg)
                return msg
            }
            self.broadcastWS([
                "type": "run_finished",
                "chatJid": Self.runtimeJid,
                "runId": runId,
                "reason": "completed",
                "finishedAt": "2026-12-08T01:02:30.000Z",
            ])
            self.broadcastWS([
                "type": "new_message",
                "chatJid": Self.workspaceJid,
                "agentId": Self.sessionId,
                "message": durableReply,
            ])
        }
    }

    // MARK: - Request Recording & HTTP Response

    func recordHandled(_ method: String, _ path: String, status: String) {
        lock.withLock {
            _handledRequests.append("\(method) \(path) -> \(status)")
        }
    }

    func recordInvalidRoute(_ method: String, _ path: String) {
        lock.withLock {
            _invalidRouteRequests.append("\(method) \(path)")
            _handledRequests.append("\(method) \(path) -> 404 Not Found [INVALID_ROUTE]")
        }
    }

    func recordUnmappedRead(_ method: String, _ path: String) {
        lock.withLock {
            _unmappedReadRequests.append("\(method) \(path)")
            _handledRequests.append("\(method) \(path) -> 404 Not Found [UNMAPPED_READ]")
        }
    }

    func sendJSON(
        conn: NWConnection,
        status: String,
        extraHeaders: [String: String] = [:],
        object: Any
    ) {
        let body = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        var headerLines = [
            "HTTP/1.1 \(status)",
            "Content-Type: application/json; charset=utf-8",
            "Content-Length: \(body.count)",
            "Connection: close",
        ]
        for (key, value) in extraHeaders {
            headerLines.append("\(key): \(value)")
        }
        var response = Data((headerLines.joined(separator: "\r\n") + "\r\n\r\n").utf8)
        response.append(body)
        conn.send(content: response, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    // MARK: - HTTP & WebSocket Transport

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        readHTTPRequest(on: conn, buffer: Data())
    }

    private func readHTTPRequest(on conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            if error != nil {
                conn.cancel()
                return
            }
            var nextBuffer = buffer
            if let content { nextBuffer.append(content) }

            let headerEndMarker = Data("\r\n\r\n".utf8)
            guard let headerRange = nextBuffer.range(of: headerEndMarker) else {
                if isComplete || nextBuffer.count > 65536 {
                    conn.cancel()
                } else {
                    self.readHTTPRequest(on: conn, buffer: nextBuffer)
                }
                return
            }

            let headerData = nextBuffer[..<headerRange.lowerBound]
            let bodyStart = headerRange.upperBound
            let headerStr = String(decoding: headerData, as: UTF8.self)
            let lines = headerStr.components(separatedBy: "\r\n")
            guard let requestLine = lines.first else {
                conn.cancel()
                return
            }
            let parts = requestLine.split(separator: " ")
            guard parts.count >= 2 else {
                conn.cancel()
                return
            }
            let method = String(parts[0])
            let rawTarget = String(parts[1])

            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                if let colon = line.firstIndex(of: ":") {
                    let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                    let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    headers[key] = val
                }
            }

            let contentLength: Int
            if let rawLength = headers["content-length"] {
                let trimmed = rawLength.trimmingCharacters(in: .whitespaces)
                guard let parsed = Int(trimmed), parsed >= 0, parsed <= Self.maxHTTPBodyBytes else {
                    self.sendJSON(conn: conn, status: "400 Bad Request", object: ["error": "invalid_content_length"])
                    return
                }
                contentLength = parsed
            } else {
                contentLength = 0
            }

            let availableBody = nextBuffer.count - bodyStart
            if availableBody < contentLength {
                if isComplete { conn.cancel() } else { self.readHTTPRequest(on: conn, buffer: nextBuffer) }
                return
            }

            let bodyData = Data(nextBuffer[bodyStart ..< (bodyStart + contentLength)])

            if headers["upgrade"]?.lowercased() == "websocket",
               let wsKey = headers["sec-websocket-key"] {
                let wsPath = URLComponents(string: "http://127.0.0.1" + rawTarget)?.path ?? rawTarget
                self.lock.withLock {
                    self._handledRequests.append("WS \(wsPath) -> 101 Switching Protocols")
                }
                self.upgradeToWebSocket(conn: conn, key: wsKey)
                return
            }

            self.routeHTTP(conn: conn, method: method, rawTarget: rawTarget, bodyData: bodyData)
        }
    }

    private func upgradeToWebSocket(conn: NWConnection, key: String) {
        let magic = key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        let digest = Insecure.SHA1.hash(data: Data(magic.utf8))
        let accept = Data(digest).base64EncodedString()
        let response =
            "HTTP/1.1 101 Switching Protocols\r\n" +
            "Upgrade: websocket\r\n" +
            "Connection: Upgrade\r\n" +
            "Sec-WebSocket-Accept: \(accept)\r\n\r\n"

        conn.send(content: Data(response.utf8), completion: .contentProcessed { [weak self] _ in
            guard let self else { return }
            self.lock.withLock {
                self.wsClients.append(conn)
                self._wsConnectionCount += 1
            }
            self.drainWSClientFrames(conn: conn, buffer: Data())
        })
    }

    private func drainWSClientFrames(conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            if error != nil || isComplete {
                self.lock.withLock {
                    self.wsClients.removeAll { $0 === conn }
                }
                conn.cancel()
                return
            }
            var nextBuffer = buffer
            if let content { nextBuffer.append(content) }

            while true {
                switch Self.parseNextWSClientFrame(from: &nextBuffer) {
                case .incomplete:
                    self.drainWSClientFrames(conn: conn, buffer: nextBuffer)
                    return
                case .protocolError:
                    self.lock.withLock {
                        self.wsClients.removeAll { $0 === conn }
                    }
                    conn.cancel()
                    return
                case let .frame(opcode, payload):
                    if opcode == 0x09 {
                        let pong = Self.makeWSFrame(opcode: 0x0A, payload: payload)
                        conn.send(content: pong, completion: .contentProcessed { _ in })
                    } else if opcode == 0x08 {
                        conn.send(content: Data([0x88, 0x00]), completion: .contentProcessed { _ in
                            conn.cancel()
                        })
                        self.lock.withLock {
                            self.wsClients.removeAll { $0 === conn }
                        }
                        return
                    }
                }
            }
        }
    }

    private enum WSFrameParseResult {
        case incomplete
        case protocolError
        case frame(opcode: UInt8, payload: Data)
    }

    /// Parses one complete RFC 6455 client frame from `buffer`, removing its bytes on success.
    /// Handles coalesced frames, fragmented TCP reads, 16-bit/64-bit extended lengths, and unmasking.
    private static func parseNextWSClientFrame(from buffer: inout Data) -> WSFrameParseResult {
        guard buffer.count >= 2 else { return .incomplete }
        let start = buffer.startIndex
        let byte0 = buffer[start]
        let byte1 = buffer[start + 1]
        let opcode = byte0 & 0x0F
        let masked = (byte1 & 0x80) != 0
        let lenIndicator = Int(byte1 & 0x7F)

        var cursor = start + 2
        let payloadLen: Int
        if lenIndicator < 126 {
            payloadLen = lenIndicator
        } else if lenIndicator == 126 {
            guard buffer.count >= 4 else { return .incomplete }
            payloadLen = (Int(buffer[cursor]) << 8) | Int(buffer[cursor + 1])
            cursor += 2
        } else {
            guard buffer.count >= 10 else { return .incomplete }
            var length64: UInt64 = 0
            for offset in 0..<8 {
                length64 = (length64 << 8) | UInt64(buffer[cursor + offset])
            }
            guard length64 <= UInt64(maxHTTPBodyBytes) else { return .protocolError }
            payloadLen = Int(length64)
            cursor += 8
        }

        guard payloadLen <= maxHTTPBodyBytes else { return .protocolError }

        let maskLen = masked ? 4 : 0
        let headerBytes = (cursor - start) + maskLen
        let totalBytes = headerBytes + payloadLen
        guard buffer.count >= totalBytes else { return .incomplete }

        var payload = Data()
        payload.reserveCapacity(payloadLen)
        if masked {
            let mask = [
                buffer[cursor],
                buffer[cursor + 1],
                buffer[cursor + 2],
                buffer[cursor + 3],
            ]
            let payloadStart = cursor + 4
            for i in 0..<payloadLen {
                payload.append(buffer[payloadStart + i] ^ mask[i % 4])
            }
        } else if payloadLen > 0 {
            payload.append(buffer[cursor..<(cursor + payloadLen)])
        }

        buffer.removeFirst(totalBytes)
        return .frame(opcode: opcode, payload: payload)
    }

    private static func makeWSTextFrame(_ text: String) -> Data {
        makeWSFrame(opcode: 0x01, payload: Data(text.utf8))
    }

    private static func makeWSFrame(opcode: UInt8, payload: Data) -> Data {
        var frame = Data()
        frame.append(0x80 | (opcode & 0x0F))
        if payload.count < 126 {
            frame.append(UInt8(payload.count))
        } else if payload.count <= Int(UInt16.max) {
            frame.append(126)
            var len = UInt16(payload.count).bigEndian
            withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        } else {
            frame.append(127)
            var len = UInt64(payload.count).bigEndian
            withUnsafeBytes(of: &len) { frame.append(contentsOf: $0) }
        }
        frame.append(payload)
        return frame
    }
}

private final class StartupStateBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _result: Result<UInt16, Error>?

    var result: Result<UInt16, Error>? {
        lock.withLock { _result }
    }

    func resolve(_ value: Result<UInt16, Error>) -> Bool {
        lock.withLock {
            guard _result == nil else { return false }
            _result = value
            return true
        }
    }
}
