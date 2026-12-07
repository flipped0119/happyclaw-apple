import Foundation
import Testing
@testable import HappyClawKit

private final class FixWireProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handle: (@Sendable (URLRequest, Data?) -> (Int, String))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var data = request.httpBody
        if data == nil, let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var bytes = [UInt8](repeating: 0, count: 4096), body = Data()
            while stream.hasBytesAvailable {
                let count = stream.read(&bytes, maxLength: bytes.count)
                if count <= 0 { break }
                body.append(bytes, count: count)
            }
            data = body
        }
        let (status, text) = Self.handle?(request, data) ?? (200, "{}")
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(text.utf8)); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("Review Kit regressions", .serialized)
struct ReviewFixTests {
    func client() -> HappyClawAPIClient {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [FixWireProtocol.self]
        return HappyClawAPIClient(baseURL: URL(string: "https://example.test")!, sessionToken: "token", session: URLSession(configuration: config), enableResponseCache: true)
    }
    @Test("Nested TodoWrite and todo_update never overwrite the main run's todo list")
    func nestedTodos() {
        var reducer = StreamTurnReducer()
        reducer.apply(StreamEventPayload(eventType: "todo_update", todos: [TodoItem(id: "main", content: "主任务", status: "pending")]))
        reducer.apply(StreamEventPayload(eventType: "tool_use_start", toolInput: #"{"todos":[{"id":"child","content":"子任务","status":"completed"}]}"#, toolName: "TodoWrite", isNested: true))
        reducer.apply(StreamEventPayload(eventType: "todo_update", todos: [], parentToolUseId: "parent"))
        #expect(reducer.todos.map(\.id) == ["main"])
    }
    @Test("Run IDs and send idempotency keys survive WebSocket decoding")
    func streamRunAndClientMessageKeys() throws {
        let event = HappyClawWebSocketClient.parseFrame(#"{"type":"stream_event","chatJid":"web:w","runId":"new","event":{"eventType":"text_delta","text":"early"}}"#)
        guard case let .streamEvent(_, payload) = event else { Issue.record("Missing delta"); return }
        #expect(payload.runId == "new")
        let message = try JSONDecoder().decode(ChatMessage.self, from: Data(#"{"id":"server","chat_jid":"web:w","sender":"alice","sender_name":"我","content":"发送","timestamp":"now","is_from_me":false,"client_message_id":"client"}"#.utf8))
        #expect(message.clientMessageId == "client")
        #expect(try JSONDecoder().decode(ChatMessage.self, from: JSONEncoder().encode(message)) == message)
    }
}

@Suite("Network path monitor")
struct NetworkPathMonitorTests {
    @Test("Initial path report never counts as a network restoration")
    func initialPathIsNotARestoration() {
        #expect(!HCNetworkPathMonitor.shouldNotifyRestored(isInitialPath: true, satisfied: true))
        #expect(!HCNetworkPathMonitor.shouldNotifyRestored(isInitialPath: false, satisfied: false))
        #expect(HCNetworkPathMonitor.shouldNotifyRestored(isInitialPath: false, satisfied: true))
    }
}
