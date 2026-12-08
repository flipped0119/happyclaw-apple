import CryptoKit
import Foundation
import Network

/// Lightweight in-process HTTP/1.1 + RFC 6455 WebSocket loopback server for real-network XCUITests.
///
/// Runs inside the UI test runner process on `127.0.0.1:<ephemeralPort>`, sharing the macOS host
/// loopback interface with the iOS Simulator app under test. Drives the real `ServerLoginView` ->
/// `HappyClawAPIClient` -> `HappyClawWebSocketClient` -> `AppStore` -> `ChatFeatureView` pipeline
/// without `--demo`.
final class LoopbackHappyClawUITestServer: @unchecked Sendable {
    static let workspaceJid = "web:ws-ui-e2e"
    static let secondaryWorkspaceJid = "web:ws-ui-e2e-2"
    static let sessionId = "sess-ui-e2e-1"
    static let secondarySessionId = "sess-ui-e2e-2"
    static let runtimeJid = "\(workspaceJid)#agent:\(sessionId)"
    static let secondaryRuntimeJid = "\(secondaryWorkspaceJid)#agent:\(secondarySessionId)"
    private static let knownWorkspaceJids: Set<String> = [workspaceJid, secondaryWorkspaceJid]
    private static let knownGroupJids: Set<String> = [workspaceJid, secondaryWorkspaceJid, runtimeJid, secondaryRuntimeJid]
    static let expectedUsername = "e2e-tester"
    static let expectedPassword = "e2e-pass-123"
    static let initialAssistantMessage = "历史助手回复 E2E-0"
    static let streamedReplyPrefix = "正在通过真实 WebSocket "
    static let streamedReplySuffix = "验证端到端交互闭环。 [E2E-OK]"
    static var fullStreamedReply: String { streamedReplyPrefix + streamedReplySuffix }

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
    private let lock = NSLock()

    private(set) var port: UInt16 = 0
    private var wsClients: [NWConnection] = []
    private var _wsConnectionCount = 0
    private var _probeRequestCount = 0
    private var _loginRequestCount = 0
    private var _sentMessageContents: [String] = []
    private var _handledRequests: [String] = []
    private var _unexpectedRequests: [String] = []
    private var nextMessageCounter = 1
    private var persistedMessages: [[String: Any]]

    var baseURLString: String { "http://127.0.0.1:\(port)" }

    var wsConnectionCount: Int { lock.withLock { _wsConnectionCount } }
    var probeRequestCount: Int { lock.withLock { _probeRequestCount } }
    var loginRequestCount: Int { lock.withLock { _loginRequestCount } }
    var sentMessageContents: [String] { lock.withLock { _sentMessageContents } }
    var handledRequests: [String] { lock.withLock { _handledRequests } }
    var unexpectedRequests: [String] { lock.withLock { _unexpectedRequests } }
    var requestLogSummary: String {
        lock.withLock {
            let handled = _handledRequests.joined(separator: "\n")
            let unexpected = _unexpectedRequests.isEmpty ? "(none)" : _unexpectedRequests.joined(separator: "\n")
            return """
            === Handled Requests (\(_handledRequests.count)) ===
            \(handled)

            === Unexpected Requests (\(_unexpectedRequests.count)) ===
            \(unexpected)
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
                "is_from_me": 0,
            ],
            [
                "id": "m-ui-e2e-hist-assistant",
                "chat_jid": Self.runtimeJid,
                "sender": "assistant",
                "sender_name": "HappyClaw",
                "content": Self.initialAssistantMessage,
                "timestamp": "2026-12-08T00:01:10.000Z",
                "is_from_me": 1,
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

    /// Appends a durable assistant message to the primary session and broadcasts it over WebSocket,
    /// waiting for active WebSocket sends to flush before returning so callers do not need arbitrary sleeps.
    func appendAwayAssistantMessage(_ content: String) {
        let msg: [String: Any] = lock.withLock {
            let idx = nextMessageCounter
            nextMessageCounter += 1
            let created: [String: Any] = [
                "id": "m-ui-e2e-away-\(idx)",
                "chat_jid": Self.runtimeJid,
                "sender": "assistant",
                "sender_name": "HappyClaw",
                "content": content,
                "timestamp": String(format: "2026-12-08T02:%02d:00.000Z", min(idx, 59)),
                "is_from_me": true,
            ]
            persistedMessages.append(created)
            return created
        }
        broadcastWS([
            "type": "new_message",
            "chatJid": Self.workspaceJid,
            "agentId": Self.sessionId,
            "message": msg,
        ], waitForFlush: true)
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

    // MARK: - HTTP & WebSocket Handling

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
                if isComplete { conn.cancel() } else { self.readHTTPRequest(on: conn, buffer: nextBuffer) }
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

            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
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
        let maxFramePayload = 16 * 1024 * 1024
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
            guard length64 <= UInt64(maxFramePayload) else { return .protocolError }
            payloadLen = Int(length64)
            cursor += 8
        }

        guard payloadLen <= maxFramePayload else { return .protocolError }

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

    private func recordHandled(_ method: String, _ path: String, status: String) {
        lock.withLock {
            _handledRequests.append("\(method) \(path) -> \(status)")
        }
    }

    private static func extractValidatedJid(
        from path: String,
        prefix: String,
        suffix: String,
        allowed: Set<String>
    ) -> String? {
        guard path.hasPrefix(prefix), path.hasSuffix(suffix) else { return nil }
        let start = path.index(path.startIndex, offsetBy: prefix.count)
        let end = path.index(path.endIndex, offsetBy: -suffix.count)
        guard start < end else { return nil }
        let raw = String(path[start..<end])
        let jid = raw.removingPercentEncoding ?? raw
        return allowed.contains(jid) ? jid : nil
    }

    private static func parseHydrateRoute(from path: String) -> (jid: String, isPrimary: Bool)? {
        guard path.hasPrefix("/api/groups/"), path.hasSuffix("/hydrate") else { return nil }
        let inner = String(path.dropFirst("/api/groups/".count).dropLast("/hydrate".count))
        let parts = inner.components(separatedBy: "/sessions/")
        guard parts.count == 2 else { return nil }
        let jid = parts[0].removingPercentEncoding ?? parts[0]
        let sid = parts[1].removingPercentEncoding ?? parts[1]
        if jid == workspaceJid && sid == sessionId { return (jid, true) }
        if jid == secondaryWorkspaceJid && sid == secondarySessionId { return (jid, false) }
        return nil
    }

    private static func sessionPayload(isPrimary: Bool) -> [String: Any] {
        [
            "id": isPrimary ? sessionId : secondarySessionId,
            "name": isPrimary ? "E2E 实时对话" : "第二工作区对话",
            "kind": "conversation",
            "status": "idle",
            "created_at": "2026-12-08T00:00:00.000Z",
        ]
    }

    private func routeHTTP(conn: NWConnection, method: String, rawTarget: String, bodyData: Data) {
        let components = URLComponents(string: "http://127.0.0.1" + rawTarget)
        let path = components?.path ?? rawTarget
        let bodyJSON = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]

        switch (method, path) {
        case ("GET", "/api/auth/status"):
            lock.withLock { _probeRequestCount += 1 }
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["initialized": true, "deploymentMode": "self-hosted"])

        case ("GET", "/api/auth/passkey/apple-bridge"), ("GET", "/api/capabilities"):
            recordHandled(method, path, status: "404 Not Found")
            sendJSON(conn: conn, status: "404 Not Found", object: ["error": "not configured"])

        case ("POST", "/api/auth/login"):
            lock.withLock { _loginRequestCount += 1 }
            let username = (bodyJSON["username"] as? String) ?? ""
            let password = (bodyJSON["password"] as? String) ?? ""
            guard username == Self.expectedUsername && password == Self.expectedPassword else {
                recordHandled(method, path, status: "401 Unauthorized")
                sendJSON(conn: conn, status: "401 Unauthorized", object: ["error": "用户名或密码错误"])
                return
            }
            recordHandled(method, path, status: "200 OK")
            sendJSON(
                conn: conn,
                status: "200 OK",
                extraHeaders: ["Set-Cookie": "happyclaw_session=ui-e2e-session-token; Path=/; HttpOnly"],
                object: ["user": Self.testUserPayload, "session_token": "ui-e2e-session-token"]
            )

        case ("GET", "/api/auth/me"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["user": Self.testUserPayload])

        case ("POST", "/api/auth/logout"), ("GET", "/api/status"),
             ("POST", "/api/push/apns/register"), ("POST", "/api/push/apns/unregister"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["ok": true])

        case ("GET", "/api/groups"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: [
                "groups": [
                    Self.workspaceJid: [
                        "jid": Self.workspaceJid,
                        "name": "E2E 主工作区",
                        "folder": "main",
                        "is_home": true,
                        "is_my_home": true,
                        "interaction_mode": "assistant",
                        "added_at": "2026-12-08T00:00:00.000Z",
                    ],
                    Self.secondaryWorkspaceJid: [
                        "jid": Self.secondaryWorkspaceJid,
                        "name": "E2E 项目工作区",
                        "folder": "project-2",
                        "is_home": false,
                        "is_my_home": false,
                        "interaction_mode": "assistant",
                        "added_at": "2026-12-07T00:00:00.000Z",
                    ],
                ],
                "sessions_by_group": [
                    Self.workspaceJid: [Self.sessionPayload(isPrimary: true)],
                    Self.secondaryWorkspaceJid: [Self.sessionPayload(isPrimary: false)],
                ],
                "sessions_page_by_group": [
                    Self.workspaceJid: ["total": 1, "limit": 50, "hasMore": false],
                    Self.secondaryWorkspaceJid: ["total": 1, "limit": 50, "hasMore": false],
                ],
            ])

        case ("GET", let p) where Self.parseHydrateRoute(from: p) != nil:
            let route = Self.parseHydrateRoute(from: p)
            let msgs: [[String: Any]] = (route?.isPrimary == true) ? lock.withLock { Array(persistedMessages) } : []
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: [
                "messages": msgs,
                "hasMore": false,
                "followUps": [],
                "contextUsage": ["usedTokens": 6400, "contextWindow": 200000, "percentage": 3.2],
            ])

        case ("GET", let p) where Self.extractValidatedJid(
            from: p, prefix: "/api/groups/", suffix: "/agents", allowed: Self.knownWorkspaceJids
        ) != nil:
            let jid = Self.extractValidatedJid(
                from: p, prefix: "/api/groups/", suffix: "/agents", allowed: Self.knownWorkspaceJids
            )
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: [
                "agents": [Self.sessionPayload(isPrimary: jid == Self.workspaceJid)],
            ])

        case ("GET", let p) where Self.extractValidatedJid(
            from: p, prefix: "/api/groups/", suffix: "/sessions", allowed: Self.knownWorkspaceJids
        ) != nil:
            let jid = Self.extractValidatedJid(
                from: p, prefix: "/api/groups/", suffix: "/sessions", allowed: Self.knownWorkspaceJids
            )
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: [
                "sessions": [Self.sessionPayload(isPrimary: jid == Self.workspaceJid)],
            ])

        case ("GET", let p) where Self.extractValidatedJid(
            from: p, prefix: "/api/groups/", suffix: "/messages", allowed: Self.knownGroupJids
        ) != nil:
            let jid = Self.extractValidatedJid(
                from: p, prefix: "/api/groups/", suffix: "/messages", allowed: Self.knownGroupJids
            )
            let isPrimary = (jid == Self.workspaceJid || jid == Self.runtimeJid)
            let msgs: [[String: Any]] = isPrimary ? lock.withLock { Array(persistedMessages.reversed()) } : []
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["messages": msgs, "hasMore": false])

        case ("POST", "/api/messages"):
            let content = (bodyJSON["content"] as? String) ?? ""
            let (msgId, runId, timestamp) = lock.withLock { () -> (String, String, String) in
                let idx = nextMessageCounter
                nextMessageCounter += 1
                _sentMessageContents.append(content)
                let userMsgId = "m-ui-e2e-user-\(idx)"
                let ts = String(format: "2026-12-08T01:%02d:10.000Z", min(idx, 59))
                persistedMessages.append([
                    "id": userMsgId,
                    "chat_jid": Self.runtimeJid,
                    "sender": "user-1",
                    "sender_name": "E2E Tester",
                    "content": content,
                    "timestamp": ts,
                    "is_from_me": false,
                ])
                return (userMsgId, "run-ui-e2e-\(idx)", ts)
            }
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: [
                "success": true,
                "messageId": msgId,
                "timestamp": timestamp,
                "disposition": "started",
                "runId": runId,
            ])
            scheduleLiveStreamingReply(runId: runId)

        case ("GET", let p) where Self.extractValidatedJid(
            from: p, prefix: "/api/groups/", suffix: "/context-usage", allowed: Self.knownGroupJids
        ) != nil:
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: [
                "usedTokens": 6400, "contextWindow": 200000, "percentage": 3.2,
            ])

        case ("GET", let p) where Self.extractValidatedJid(
            from: p, prefix: "/api/groups/", suffix: "/files", allowed: Self.knownGroupJids
        ) != nil:
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["entries": []])

        case ("GET", let p) where Self.extractValidatedJid(
            from: p, prefix: "/api/groups/", suffix: "/model-options", allowed: Self.knownGroupJids
        ) != nil:
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["options": []])

        case ("GET", let p) where Self.extractValidatedJid(
            from: p, prefix: "/api/groups/", suffix: "/model-selection", allowed: Self.knownGroupJids
        ) != nil:
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: [
                "selectedModel": "claude-opus-4-6", "selectedEffort": "high", "options": [],
            ])

        case ("GET", "/api/audio/transcribe/status"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["configured": false])

        case ("GET", "/api/follow-ups"), ("GET", "/api/inbox"), ("GET", "/api/pending-inbox"), ("GET", "/api/work-items"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["items": []])

        case ("GET", let p) where Self.extractValidatedJid(
            from: p, prefix: "/api/workspaces/", suffix: "/work-items", allowed: Self.knownWorkspaceJids
        ) != nil:
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["items": []])

        case ("GET", "/api/skills"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["skills": []])

        case ("GET", "/api/agent-profiles"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["profiles": []])

        case ("GET", "/api/automations"):
            recordHandled(method, path, status: "200 OK")
            sendJSON(conn: conn, status: "200 OK", object: ["automations": []])

        default:
            lock.withLock {
                _unexpectedRequests.append("\(method) \(path)")
                _handledRequests.append("\(method) \(path) -> 404 Not Found [UNEXPECTED]")
            }
            sendJSON(conn: conn, status: "404 Not Found", object: [
                "error": "unexpected_route",
                "method": method,
                "path": path,
            ])
        }
    }

    private func scheduleLiveStreamingReply(runId: String) {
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

    private static let testUserPayload: [String: String] = [
        "id": "user-1",
        "username": expectedUsername,
        "display_name": "E2E Tester",
        "role": "admin",
        "status": "active",
    ]

    private func sendJSON(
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
