import Foundation
import Testing
@testable import HappyClawKit

@Suite("Incremental REST: pending questions, list cursor, message delta")
struct IncrementalAPITests {
    private let transport = StubHTTPTransport()
    private func makeClient() -> HappyClawAPIClient {
        HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, transport: transport)
    }
    private func serve(_ json: String, status: Int = 200, check: (@Sendable (URLRequest) -> Void)? = nil) {
        let body = Data(json.utf8)
        transport.handler = { request in
            check?(request)
            return StubHTTPTransport.response(for: request, status: status, data: body)
        }
    }
    private static func query(_ request: URLRequest) -> [String: String] {
        let items = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems ?? []
        var map: [String: String] = [:]
        for item in items { map[item.name] = item.value }
        return map
    }
    private static func message(_ id: String, _ seq: Int) -> String {
        #"{"id":"\#(id)","chat_jid":"web:w#agent:s","sender":"u","sender_name":"U","content":"x","timestamp":"2026-12-01T08:00:00.000Z","ingest_sequence":\#(seq),"is_from_me":false}"#
    }

    @Test func pendingQuestionsDecodeAndRouteMissing() async throws {
        serve(#"{"questions":[{"chatJid":"web:w#agent:s","workspaceJid":"web:w","sessionId":"s","turnId":"t","toolUseId":"u","questions":[{"question":"发布？","multiSelect":false,"options":["是"],"descriptions":[]}],"askedAt":1733040000000}]}"#) {
            #expect($0.url?.path == "/api/inbox/pending-questions")
        }
        let questions = try #require(try await makeClient().fetchPendingQuestions())
        #expect(questions.count == 1)
        #expect(questions.first?.questions.first?.question == "发布？")
        #expect(questions.first?.askedAt == "1733040000000")
        serve(#"{"error":"Not found"}"#, status: 404)
        #expect(try await makeClient().fetchPendingQuestions() == nil)
        serve(#"{"error":"boom"}"#, status: 500)
        await #expect(throws: (any Error).self) { _ = try await makeClient().fetchPendingQuestions() }
    }

    @Test func messageDeltaHonoredOnlyWithoutHasMore() async throws {
        serve(#"{"messages":[\#(Self.message("b", 6)),\#(Self.message("a", 5))]}"#) {
            #expect(Self.query($0)["afterSequence"] == "4")
        }
        let delta = try await makeClient().fetchMessagesAfter(workspaceJid: "web:w", sessionId: "s", afterSequence: 4)
        #expect(delta.honored)
        #expect(delta.messages.map(\.id) == ["a", "b"])
        serve(#"{"messages":[\#(Self.message("a", 5))],"hasMore":true}"#)
        #expect(try await makeClient().fetchMessagesAfter(workspaceJid: "web:w", sessionId: "s", afterSequence: 4).honored == false)
        serve(#"{"messages":[\#(Self.message("old", 3))]}"#)
        #expect(try await makeClient().fetchMessagesAfter(workspaceJid: "web:w", sessionId: "s", afterSequence: 4).honored == false)
    }
}
