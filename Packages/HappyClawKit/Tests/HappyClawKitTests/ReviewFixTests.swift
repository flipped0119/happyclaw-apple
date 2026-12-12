import Foundation
import Testing
@testable import HappyClawKit

@Suite("Review Kit regressions")
struct ReviewFixTests {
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
    @Test("Interface-change resumes are rate limited")
    func interfaceChangeMinInterval() {
        let now = Date()
        #expect(HCNetworkPathMonitor.allowsInterfaceChangeNotify(lastNotifiedAt: nil, now: now))
        #expect(!HCNetworkPathMonitor.allowsInterfaceChangeNotify(lastNotifiedAt: now.addingTimeInterval(-3), now: now))
        #expect(HCNetworkPathMonitor.allowsInterfaceChangeNotify(
            lastNotifiedAt: now.addingTimeInterval(-HCNetworkPathMonitor.interfaceChangeMinInterval), now: now))
        #expect(HCNetworkPathMonitor.interfaceChangeDelay(lastNotifiedAt: nil, now: now) == 0)
        #expect(HCNetworkPathMonitor.interfaceChangeDelay(lastNotifiedAt: now.addingTimeInterval(-3), now: now)
            == HCNetworkPathMonitor.interfaceChangeMinInterval - 3)
        #expect(HCNetworkPathMonitor.interfaceChangeDelay(lastNotifiedAt: now.addingTimeInterval(-60), now: now) == 0)
    }

    @Test("Initial path report never counts as a network restoration")
    func initialPathIsNotARestoration() {
        #expect(!HCNetworkPathMonitor.shouldNotifyRestored(isInitialPath: true, satisfied: true))
        #expect(!HCNetworkPathMonitor.shouldNotifyRestored(isInitialPath: false, satisfied: false))
        #expect(HCNetworkPathMonitor.shouldNotifyRestored(isInitialPath: false, satisfied: true))
    }
}
