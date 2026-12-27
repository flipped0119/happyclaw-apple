import Foundation
import Testing
@testable import HappyClawKit

private final class PongProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    private var callback: (@Sendable ((any Error)?) -> Void)?
    func store(_ callback: @escaping @Sendable ((any Error)?) -> Void) { lock.withLock { self.callback = callback } }
    func close() { lock.withLock { closed = true } }
    var isClosed: Bool { lock.withLock { closed } }
    func finish() { lock.withLock { callback }?(nil) }
}

@Suite("Audit regressions")
struct AuditRegressionTests {
    @Test("Pong timeout closes the socket and returns even when its callback never fires")
    func missingPong() async {
        let probe = PongProbe()
        let start = ContinuousClock.now
        do {
            try await waitForPong(timeout: .milliseconds(20), send: { probe.store($0) }, close: { probe.close() })
            Issue.record("Missing Pong should time out")
        } catch {
            #expect((error as? URLError)?.code == .timedOut)
        }
        #expect(ContinuousClock.now - start < .seconds(1))
        // The socket is closed before the waiter resumes, so no yielding is needed.
        #expect(probe.isClosed)
        probe.finish() // A late callback must not resume the continuation twice.
    }

    @Test("Pong cancellation returns without a callback")
    func cancelledPong() async {
        let probe = PongProbe()
        let task = Task {
            try await waitForPong(send: { probe.store($0) }, close: { probe.close() })
        }
        task.cancel()
        do { try await task.value; Issue.record("Expected cancellation") }
        catch { #expect(error is CancellationError) }
        #expect(probe.isClosed)
        probe.finish()
    }

    @Test("Successful Pong cancels its watchdog")
    func receivedPong() async throws {
        let probe = PongProbe()
        try await waitForPong(timeout: .milliseconds(10), send: { $0(nil) }, close: { probe.close() })
        try await Task.sleep(for: .milliseconds(30))
        #expect(!probe.isClosed)
    }

    @Test("Equal-length images sharing their header have different content keys")
    func attachmentDigest() {
        let prefix = Data(repeating: 0x89, count: 32)
        let first = MessageAttachment(type: "image", data: (prefix + Data([1, 2])).base64EncodedString(), mimeType: "image/png")
        let second = MessageAttachment(type: "image", data: (prefix + Data([2, 1])).base64EncodedString(), mimeType: "image/png")
        #expect(first.data.count == second.data.count)
        #expect(first.data.prefix(24) == second.data.prefix(24))
        #expect(first.id != second.id)
        #expect(first.id == first.id)
    }
    @Test("Attachment derived digest preserves legacy Codable shape and Equatable semantics")
    func attachmentCodable() throws {
        for json in [
            #"{"type":"image","data":"aGVsbG8="}"#,
            #"{"type":"image","data":"aGVsbG8=","mimeType":"image/png","name":"hello.png","hasOriginal":true,"originalBytes":100}"#,
            #"{"type":"file","data":"not base64!","mimeType":null}"#,
        ] {
            let legacy = Data(json.utf8)
            let attachment = try JSONDecoder().decode(MessageAttachment.self, from: legacy)
            let initialized = MessageAttachment(type: attachment.type, data: attachment.data, mimeType: attachment.mimeType,
                                                name: attachment.name, hasOriginal: attachment.hasOriginal, originalBytes: attachment.originalBytes)
            #expect(attachment == initialized)
            #expect(attachment.contentDigest.count == 64)
            let encoded = try JSONEncoder().encode(attachment)
            #expect(try JSONDecoder().decode(MessageAttachment.self, from: encoded) == attachment)
            let object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
            #expect(object["contentDigest"] == nil)
            #expect(attachment.id.hasSuffix(attachment.contentDigest))
        }
    }

    @Test("Structured tool input survives streaming, snapshot reconstruction and legacy decoding")
    func fullToolInput() throws {
        let frame = #"{"type":"stream_event","chatJid":"web:test#agent:s","event":{"eventType":"tool_use_start","toolUseId":"t","toolName":"Bash","toolInput":{"command":"echo complete input"}}}"#
        guard case let .streamEvent(_, payload) = HappyClawWebSocketClient.parseFrame(frame) else {
            Issue.record("Missing stream event"); return
        }
        var reducer = StreamTurnReducer()
        reducer.apply(payload)
        #expect(reducer.steps.first?.toolInput?.contains("echo complete input") == true)
        let snapshot = #"{"type":"stream_snapshot","chatJid":"web:test#agent:s","snapshot":{"activeTools":[{"toolUseId":"t","toolName":"Bash","toolInput":{"command":"snapshot input"}}]}}"#
        guard case let .streamSnapshot(_, _, payload) = HappyClawWebSocketClient.parseFrame(snapshot) else {
            Issue.record("Missing snapshot"); return
        }
        reducer.applySnapshot(payload)
        #expect(reducer.steps.first?.toolInput?.contains("snapshot input") == true)
        let legacy = Data(#"{"id":"old","kind":"tool","at":0,"status":"done"}"#.utf8)
        #expect(try JSONDecoder().decode(StreamingStep.self, from: legacy).toolInput == nil)
    }

    @Test("Cached GET response hits within TTL using scalar Date comparison")
    func cachedGETResponseServesWithinTTL() async throws {
        final class HitCounter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() -> Int { lock.withLock { value += 1; return value } }
            var current: Int { lock.withLock { value } }
        }
        struct GroupsTransport: HTTPTransport {
            let hits: HitCounter
            func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
                _ = hits.increment()
                let url = request.url ?? URL(string: "https://claw.example.com/api/groups")!
                let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                let body = #"{"groups":{"web:home":{"name":"Home","folder":"main","is_my_home":true}}}"#
                return (Data(body.utf8), response)
            }
        }

        let hits = HitCounter()
        let client = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok",
            transport: GroupsTransport(hits: hits),
            enableResponseCache: true
        )
        let first = try await client.fetchWorkspaces()
        let second = try await client.fetchWorkspaces()
        #expect(first.count == 1)
        #expect(second.count == 1)
        #expect(hits.current == 1)
    }

}
