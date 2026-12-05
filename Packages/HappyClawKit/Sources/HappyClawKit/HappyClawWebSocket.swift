import Foundation

public enum HappyClawSocketEvent: Sendable {
    case connected
    case disconnected(reason: String?)
    case newMessage(chatJid: String, message: ChatMessage)
    case agentReply(chatJid: String, text: String, runId: String?)
    case streamEvent(chatJid: String, payload: StreamEventPayload)
    case runStarted(chatJid: String, runId: String?)
    case runFinished(chatJid: String, runId: String?)
    case agentError(chatJid: String, message: String)
}

enum WebSocketRawMessage: Sendable {
    case text(String)
    case data(Data)
}

protocol WebSocketTransport: Sendable {
    func open() async throws
    func receive() async throws -> WebSocketRawMessage
    func close()
}

private final class URLSessionWebSocketTransport: NSObject, URLSessionWebSocketDelegate, WebSocketTransport, @unchecked Sendable {
    private let task: URLSessionWebSocketTask
    private let lock = NSLock()
    private var openContinuation: CheckedContinuation<Void, any Error>?
    private var openResult: Result<Void, any Error>?

    init(task: URLSessionWebSocketTask) {
        self.task = task
        super.init()
    }

    func open() async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                if let immediate = registerOpenContinuation(continuation) {
                    continuation.resume(with: immediate)
                } else {
                    task.delegate = self
                    task.resume()
                }
            }
        } onCancel: {
            close()
        }
    }

    func receive() async throws -> WebSocketRawMessage {
        let message = try await withTaskCancellationHandler {
            try await task.receive()
        } onCancel: { [task] in
            task.cancel(with: .goingAway, reason: nil)
        }
        switch message {
        case let .string(text):
            return .text(text)
        case let .data(data):
            return .data(data)
        @unknown default:
            return .data(Data())
        }
    }

    func close() {
        task.cancel(with: .goingAway, reason: nil)
        finishOpen(with: .failure(CancellationError()))
    }

    private func registerOpenContinuation(
        _ continuation: CheckedContinuation<Void, any Error>
    ) -> Result<Void, any Error>? {
        lock.withLock {
            if let existing = openResult {
                return existing
            }
            openContinuation = continuation
            return nil
        }
    }

    private func finishOpen(with outcome: Result<Void, any Error>) {
        let continuation: CheckedContinuation<Void, any Error>? = lock.withLock {
            guard openResult == nil else {
                return nil
            }
            openResult = outcome
            let pending = openContinuation
            openContinuation = nil
            return pending
        }
        continuation?.resume(with: outcome)
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didOpenWithProtocol protocol: String?
    ) {
        finishOpen(with: .success(()))
    }

    func urlSession(
        _ session: URLSession,
        webSocketTask: URLSessionWebSocketTask,
        didCloseWith closeCode: URLSessionWebSocketTask.CloseCode,
        reason: Data?
    ) {
        finishOpen(with: .failure(URLError(.networkConnectionLost)))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        finishOpen(with: .failure(error ?? URLError(.networkConnectionLost)))
    }
}

public actor HappyClawWebSocketClient {
    typealias TransportFactory = @Sendable (URLRequest) -> any WebSocketTransport
    typealias SleepHandler = @Sendable (UInt64) async throws -> Void

    private let baseURL: URL
    private let sessionToken: String
    private let transportFactory: TransportFactory
    private let sleepHandler: SleepHandler
    private var activeTransport: (any WebSocketTransport)?
    private var receiveTask: Task<Void, Never>?
    private var isStopped = false
    private var connectionGeneration: UInt64 = 0

    public init(baseURL: URL, sessionToken: String, session: URLSession = .shared) {
        self.baseURL = baseURL
        self.sessionToken = sessionToken
        self.transportFactory = { request in
            URLSessionWebSocketTransport(task: session.webSocketTask(with: request))
        }
        self.sleepHandler = { seconds in
            try await Task.sleep(nanoseconds: seconds * 1_000_000_000)
        }
    }

    init(
        baseURL: URL,
        sessionToken: String,
        transportFactory: @escaping TransportFactory,
        sleepHandler: @escaping SleepHandler
    ) {
        self.baseURL = baseURL
        self.sessionToken = sessionToken
        self.transportFactory = transportFactory
        self.sleepHandler = sleepHandler
    }

    public func events() -> AsyncStream<HappyClawSocketEvent> {
        stopActiveConnection()
        connectionGeneration &+= 1
        let generation = connectionGeneration
        isStopped = false

        let (stream, continuation) = AsyncStream.makeStream(of: HappyClawSocketEvent.self)
        let runner = Task {
            await self.connectLoop(generation: generation, continuation: continuation)
        }
        receiveTask = runner
        continuation.onTermination = { _ in
            runner.cancel()
            Task { await self.disconnectIfCurrent(generation: generation) }
        }
        return stream
    }

    public func disconnect() {
        connectionGeneration &+= 1
        isStopped = true
        stopActiveConnection()
    }

    private func disconnectIfCurrent(generation: UInt64) {
        guard generation == connectionGeneration else { return }
        disconnect()
    }

    private func stopActiveConnection() {
        receiveTask?.cancel()
        receiveTask = nil
        activeTransport?.close()
        activeTransport = nil
    }

    static func nextBackoffSeconds(after current: UInt64, max: UInt64 = 16) -> UInt64 {
        min(current * 2, max)
    }

    private func connectLoop(
        generation: UInt64,
        continuation: AsyncStream<HappyClawSocketEvent>.Continuation
    ) async {
        var backoffSeconds: UInt64 = 1

        while !Task.isCancelled && !isStopped && generation == connectionGeneration {
            guard let wsURL = makeWebSocketURL() else {
                continuation.yield(.disconnected(reason: "无效的 WebSocket 地址"))
                break
            }

            var request = URLRequest(url: wsURL)
            request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization")
            request.setValue("HappyClaw-iOS/0.1", forHTTPHeaderField: "User-Agent")

            let transport = transportFactory(request)
            activeTransport = transport

            do {
                try await transport.open()
                guard !Task.isCancelled && !isStopped && generation == connectionGeneration else {
                    transport.close()
                    break
                }
                backoffSeconds = 1
                continuation.yield(.connected)

                while !Task.isCancelled && !isStopped && generation == connectionGeneration {
                    let message = try await transport.receive()
                    switch message {
                    case let .text(text):
                        if let parsed = Self.parseFrame(text) {
                            continuation.yield(parsed)
                        }
                    case let .data(data):
                        if let text = String(data: data, encoding: .utf8),
                           let parsed = Self.parseFrame(text) {
                            continuation.yield(parsed)
                        }
                    }
                }
            } catch {
                if !isStopped && !Task.isCancelled && generation == connectionGeneration {
                    continuation.yield(.disconnected(reason: error.localizedDescription))
                }
            }

            transport.close()
            if generation == connectionGeneration {
                activeTransport = nil
            }

            guard !isStopped && !Task.isCancelled && generation == connectionGeneration else { break }
            let delay = backoffSeconds
            backoffSeconds = Self.nextBackoffSeconds(after: backoffSeconds)
            try? await sleepHandler(delay)
        }

        continuation.finish()
    }

    private func makeWebSocketURL() -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return nil
        }
        switch components.scheme?.lowercased() {
        case "https": components.scheme = "wss"
        case "http": components.scheme = "ws"
        case "wss", "ws": break
        default: return nil
        }
        let basePath = components.path.hasSuffix("/") ? String(components.path.dropLast()) : components.path
        components.path = basePath + "/ws"
        return components.url
    }

    public static func parseFrame(_ raw: String) -> HappyClawSocketEvent? {
        guard let data = raw.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else {
            return nil
        }

        let chatJid = (json["chatJid"] as? String)
            ?? (json["chat_jid"] as? String)
            ?? ""

        switch type {
        case "new_message":
            guard let msgObj = json["message"],
                  let msgData = try? JSONSerialization.data(withJSONObject: msgObj),
                  let msg = try? JSONDecoder().decode(ChatMessage.self, from: msgData) else {
                return nil
            }
            return .newMessage(chatJid: chatJid.isEmpty ? msg.chatJid : chatJid, message: msg)

        case "agent_reply":
            let text = (json["text"] as? String) ?? ""
            let runId = json["runId"] as? String
            return .agentReply(chatJid: chatJid, text: text, runId: runId)

        case "stream_event":
            guard let event = json["event"] as? [String: Any],
                  let eventType = event["eventType"] as? String else {
                return nil
            }
            let questions = parseQuestions(from: event["toolInput"])
            let payload = StreamEventPayload(
                eventType: eventType,
                text: event["text"] as? String,
                thinkingDurationMs: event["thinkingDurationMs"] as? Int,
                toolUseId: event["toolUseId"] as? String,
                toolName: event["toolName"] as? String,
                skillName: event["skillName"] as? String,
                toolInputSummary: event["toolInputSummary"] as? String,
                toolResultPreview: event["toolResultPreview"] as? String,
                isError: event["isError"] as? Bool,
                taskId: event["taskId"] as? String,
                taskDescription: event["taskDescription"] as? String,
                taskStatus: event["taskStatus"] as? String,
                summary: event["summary"] as? String,
                statusText: event["statusText"] as? String,
                progress: event["progress"] as? Bool,
                questions: questions
            )
            return .streamEvent(chatJid: chatJid, payload: payload)

        case "run_started":
            return .runStarted(chatJid: chatJid, runId: json["runId"] as? String)

        case "run_finished":
            return .runFinished(chatJid: chatJid, runId: json["runId"] as? String)

        case "agent_error":
            let message = (json["error"] as? String) ?? (json["message"] as? String) ?? "运行失败"
            return .agentError(chatJid: chatJid, message: message)

        default:
            return nil
        }
    }

    private static func parseQuestions(from raw: Any?) -> [StepQuestion]? {
        guard let dict = raw as? [String: Any] else { return nil }
        let items: [[String: Any]]
        if let list = dict["questions"] as? [[String: Any]] {
            items = list
        } else if dict["question"] is String {
            items = [dict]
        } else {
            return nil
        }

        let parsed: [StepQuestion] = items.prefix(4).compactMap { entry in
            guard let question = (entry["question"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !question.isEmpty else {
                return nil
            }
            let multi = (entry["multiSelect"] as? Bool) ?? false
            var options: [String] = []
            var descriptions: [String] = []
            if let rawOptions = entry["options"] as? [Any] {
                for item in rawOptions.prefix(10) {
                    if let optDict = item as? [String: Any],
                       let label = (optDict["label"] as? String) ?? (optDict["value"] as? String) {
                        options.append(label)
                        descriptions.append((optDict["description"] as? String) ?? "")
                    } else if let str = item as? String {
                        options.append(str)
                        descriptions.append("")
                    }
                }
            }
            guard !options.isEmpty else { return nil }
            return StepQuestion(
                question: question,
                multiSelect: multi,
                options: options,
                descriptions: descriptions
            )
        }
        return parsed.isEmpty ? nil : parsed
    }
}
