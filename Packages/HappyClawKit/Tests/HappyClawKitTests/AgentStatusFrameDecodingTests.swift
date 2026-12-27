import Foundation
import HappyClawKit
import Testing

@Suite("Agent status frames and session metadata")
struct AgentStatusFrameDecodingTests {
    private func decode(_ raw: String) throws -> AgentStatusEvent {
        let event = try #require(HappyClawWebSocketClient.parseFrame(raw))
        guard case let .agentStatus(value) = event else {
            throw DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "Expected agent_status"))
        }
        return value
    }

    @Test func camelCase() throws {
        let event = try decode(#"""
        {"type":"agent_status","chatJid":"ws","agentId":"a","status":"running","sourceKind":"work_item",
         "name":"Worker","kind":"spawn","prompt":"Go","titleGenerating":true,"spawnedFromJid":"parent"}
        """#)
        #expect(event == AgentStatusEvent(
            workspaceJid: "ws", agentId: "a", status: "running", name: "Worker", kind: "spawn",
            prompt: "Go", titleGenerating: true, spawnedFromJid: "parent", sourceKindPatch: .set("work_item")
        ))
        #expect(event.sourceKind == "work_item")
        #expect(event.runtimeJid == "ws#agent:a")
        #expect(!event.isRemoved)
    }

    @Test func snakeCase() throws {
        let event = try decode(#"""
        {"type":"agent_status","chat_jid":"ws#agent:other","agent_id":"a","status":"completed",
         "source_kind":"work_item","result_summary":"done","title_generating":false,"spawned_from_jid":"parent"}
        """#)
        #expect(event.workspaceJid == "ws")
        #expect(event.agentId == "a")
        #expect(event.sourceKind == "work_item")
        #expect(event.sourceKindPatch == .set("work_item"))
        #expect(event.resultSummary == "done")
        #expect(event.titleGenerating == false)
        #expect(event.spawnedFromJid == "parent")
    }

    @Test func clearAndOmission() throws {
        for raw in [
            #"{"type":"agent_status","chatJid":"ws#agent:a","status":"idle","sourceKind":null}"#,
            #"{"type":"agent_status","chatJid":"ws#agent:a","status":"idle","source_kind":""}"#
        ] {
            let event = try decode(raw)
            #expect(event.sourceKind == nil)
            #expect(event.sourceKindPatch == .clear)
        }
        let old = try decode(#"{"type":"agent_status","chatJid":"ws#agent:a","status":"idle"}"#)
        #expect(old.agentId == "a")
        #expect(old.sourceKind == nil)
        #expect(old.sourceKindPatch == .unchanged)
        let removed = try decode(#"{"type":"agent_status","chatJid":"ws#agent:a","status":"idle","resultSummary":"__removed__"}"#)
        #expect(removed.isRemoved)
    }

    @Test func requiredFields() {
        for raw in [
            ##"{"type":"agent_status","chatJid":"#agent:a","status":"idle"}"##,
            #"{"type":"agent_status","chatJid":"ws","status":"idle"}"#,
            #"{"type":"agent_status","chatJid":"ws#agent:a","status":""}"#
        ] {
            let event = HappyClawWebSocketClient.parseFrame(raw)
            #expect(event == nil)
        }
    }

    @Test func automationMetadata() throws {
        for key in ["automation_id", "automationId"] {
            let data = Data(#"{"id":"a","name":"A","\#(key)":"job"}"#.utf8)
            let session = try JSONDecoder().decode(SessionInfo.self, from: data)
            #expect(session.automationId == "job")
            let previous = session.withSourceKind("work_item")
            let copy = session.withPinnedAt("pin").withStatus("running").preservingSourceKind(from: previous)
            #expect(copy.sourceKind == "work_item")
            #expect(copy.automationId == "job")
            #expect(previous.preservingSourceKind(from: session.withSourceKind("automation")) == previous)
            let encoded = try JSONEncoder().encode(copy)
            let object = try #require(try JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            #expect(object["automation_id"] as? String == "job")
            #expect(object["automationId"] == nil)
        }
    }
}
