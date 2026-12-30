import Foundation
import Testing
@testable import HappyClawKit

struct WebSocketMalformedFrameTests {
    @Test("new_message rejects malformed messages", arguments: [
        "null", #""hello""#, "123", "true", "[]", #"{"unexpected":1}"#
    ])
    func malformedMessage(_ message: String) {
        let raw = #"{"type":"new_message","chatJid":"web:w1","message":\#(message)}"#
        #expect(HappyClawWebSocketClient.parseFrame(raw) == nil)
    }

    @Test("new_message preserves message fields and fills in the session JID")
    func validMessage() {
        let raw = """
        {
          "type":"new_message","chatJid":"web:w1","agentId":"s1",
          "message":{"id":"m1","sender":"u1","content":"hello","timestamp":"2026-12-05T08:00:00Z"}
        }
        """
        guard case let .newMessage(jid, message) = HappyClawWebSocketClient.parseFrame(raw) else {
            Issue.record("Expected newMessage")
            return
        }
        #expect(jid == "web:w1#agent:s1")
        #expect(message.chatJid == jid)
        #expect(message.id == "m1")
        #expect(message.sender == "u1")
        #expect(message.content == "hello")
        #expect(message.timestamp == "2026-12-05T08:00:00Z")
    }

    @Test("follow_up_update keeps all items when transition is malformed", arguments: [
        "null", #""dispatched""#, "42", "false", #"["bad"]"#, #"{"unexpected":1}"#
    ])
    func malformedTransition(_ transition: String) throws {
        try checkFollowUp(transition: transition, expected: nil)
    }

    @Test("follow_up_update keeps all items when transition is absent")
    func absentTransition() throws {
        try checkFollowUp(transition: nil, expected: nil)
    }

    @Test("follow_up_update preserves a valid transition and all items")
    func validTransition() throws {
        let transition = """
        {
          "id":"f0","delivery_status":"dispatched","delivery_run_id":"r1",
          "delivery_updated_at":"2026-12-05T08:00:00Z"
        }
        """
        try checkFollowUp(transition: transition, expected: FollowUpTransition(
            id: "f0", deliveryStatus: "dispatched", deliveryRunId: "r1", deliveryUpdatedAt: "2026-12-05T08:00:00Z"
        ))
    }

    private func checkFollowUp(transition: String?, expected: FollowUpTransition?) throws {
        let itemsJSON = """
        [
          {"id":"f2","chat_jid":"web:w1","content":"first","delivery_status":"promoting"},
          {"id":"f1","chat_jid":"web:w1","content":"second","delivery_status":"queued","delivery_mode":"queue"}
        ]
        """
        let field = transition.map { #","transition":\#($0)"# } ?? ""
        let raw = #"{"type":"follow_up_update","chatJid":"web:w1","items":\#(itemsJSON)\#(field)}"#
        guard case let .followUpUpdate(jid, items, actual) = HappyClawWebSocketClient.parseFrame(raw) else {
            Issue.record("Expected followUpUpdate")
            return
        }
        let expectedItems = try JSONDecoder().decode([QueuedFollowUp].self, from: Data(itemsJSON.utf8))
        #expect(jid == "web:w1")
        #expect(items == expectedItems)
        #expect(actual == expected)
    }

    @Test("stream_event ignores non-object toolInput", arguments: [
        "null", #""hello""#, "123", "false", #"["bad"]"#
    ])
    func malformedToolInput(_ input: String) {
        let raw = #"{"type":"stream_event","chatJid":"web:w1","event":{"eventType":"tool_use","toolInput":\#(input)}}"#
        guard case let .streamEvent(_, payload) = HappyClawWebSocketClient.parseFrame(raw) else {
            Issue.record("Expected streamEvent")
            return
        }
        #expect(payload.eventType == "tool_use")
        #expect(payload.toolInput == nil)
    }

    @Test("stream_event pretty-prints toolInput with sorted keys")
    func validToolInput() throws {
        let raw = """
        {
          "type":"stream_event","chatJid":"web:w1",
          "event":{"eventType":"tool_use","toolInput":{"z":true,"a":[1,null]}}
        }
        """
        guard case let .streamEvent(_, payload) = HappyClawWebSocketClient.parseFrame(raw) else {
            Issue.record("Expected streamEvent")
            return
        }
        let input = try #require(payload.toolInput)
        #expect(input.contains("\n"))
        #expect(input.filter { !$0.isWhitespace } == #"{"a":[1,null],"z":true}"#)
    }
}
