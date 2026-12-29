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

    @Test func pendingQuestionsDecodeUpstreamOptionObjectsAndAttachmentsFlags() async throws {
        // Upstream #1043 GET /api/inbox/pending-questions returns object options `{ label, description }`.
        serve(#"{"questions":[{"chatJid":"web:w#agent:s","workspaceJid":"web:w","sessionId":"s","turnId":"turn-1","toolUseId":"toolu_1","questions":[{"question":"选哪个？","multiSelect":false,"options":[{"label":"A","description":"说明 A"},{"label":"B","description":null},{"label":"","value":"C","description":"回退 value"},"D",123]}],"askedAt":"2026-12-26T08:00:00.000Z"}]}"#) {
            #expect($0.url?.path == "/api/inbox/pending-questions")
            #expect($0.value(forHTTPHeaderField: "Origin") == nil)
            #expect($0.value(forHTTPHeaderField: "Sec-Fetch-Site") == nil)
        }
        let questions = try #require(try await makeClient().fetchPendingQuestions())
        #expect(questions.count == 1)
        let q = try #require(questions.first?.questions.first)
        #expect(q.question == "选哪个？")
        #expect(q.multiSelect == false)
        #expect(q.options == ["A", "B", "C", "D"])
        #expect(q.descriptions == ["说明 A", "", "回退 value", ""])
        #expect(questions.first?.askedAt == "2026-12-26T08:00:00.000Z")

        // Nullable elements in explicit descriptions must never fail StepQuestion decoding.
        let nullableDesc = try JSONDecoder().decode(
            StepQuestion.self,
            from: Data(#"{"question":"继续？","options":["是","否"],"descriptions":["确认",null]}"#.utf8)
        )
        #expect(nullableDesc.options == ["是", "否"])
        #expect(nullableDesc.descriptions == ["确认", ""])

        // Upstream #1042 attachment flags: verify `unavailable` and `hidden` suppress otherwise valid attachments.
        let validImg = try JSONDecoder().decode(
            MessageAttachment.self,
            from: Data(#"{"type":"image","data":"AAAA","mimeType":"image/png","hasOriginal":true,"unavailable":false}"#.utf8)
        )
        #expect(validImg.isImage == true)
        let missingImgWithData = try JSONDecoder().decode(
            MessageAttachment.self,
            from: Data(#"{"type":"image","data":"AAAA","mimeType":"image/png","hasOriginal":true,"unavailable":true}"#.utf8)
        )
        #expect(missingImgWithData.unavailable == true)
        #expect(missingImgWithData.isImage == false)

        let validFile = try JSONDecoder().decode(
            MessageAttachment.self,
            from: Data(#"{"type":"file","path":"output/report.pdf","name":"report.pdf","hidden":false}"#.utf8)
        )
        #expect(validFile.isFile == true)
        let hiddenFileWithPath = try JSONDecoder().decode(
            MessageAttachment.self,
            from: Data(#"{"type":"file","path":"output/secret.pdf","name":"secret.pdf","hidden":true}"#.utf8)
        )
        #expect(hiddenFileWithPath.hidden == true)
        #expect(hiddenFileWithPath.isFile == false)
    }

    @Test func messageDeltaHonoredOnlyWithoutHasMore() async throws {
        serve(#"{"messages":[\#(Self.message("b", 6)),\#(Self.message("a", 5))]}"#) {
            #expect(Self.query($0)["afterSequence"] == "4")
        }
        let delta = try await makeClient().fetchMessagesAfter(workspaceJid: "web:w", sessionId: "s", afterSequence: 4)
        #expect(delta.honored)
        #expect(delta.hasMoreAfter == nil)
        #expect(delta.messages.map(\.id) == ["a", "b"])
        serve(#"{"messages":[\#(Self.message("a", 5))],"hasMore":true}"#)
        #expect(try await makeClient().fetchMessagesAfter(workspaceJid: "web:w", sessionId: "s", afterSequence: 4).honored == false)
        serve(#"{"messages":[\#(Self.message("old", 3))]}"#)
        #expect(try await makeClient().fetchMessagesAfter(workspaceJid: "web:w", sessionId: "s", afterSequence: 4).honored == false)
    }

    @Test(arguments: [true, false])
    func deltaDecodesHasMoreAfter(_ more: Bool) async throws {
        serve(#"{"messages":[\#(Self.message("a", 5))],"hasMoreAfter":\#(more)}"#)
        let delta = try await makeClient().fetchMessagesAfter(workspaceJid: "web:w", sessionId: "s", afterSequence: 4)
        #expect(delta.honored)
        #expect(delta.hasMoreAfter == more)
    }
}
