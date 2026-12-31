import Foundation
import Testing
@testable import HappyClawKit

@Suite("W3C Trace Context (traceparent) Header")
struct W3CTraceContextTests {
    private final class HeaderBox: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [String?] = []

        func append(_ value: String?) { lock.withLock { values.append(value) } }
        var last: String? { lock.withLock { values.last ?? nil } }
    }

    @Test("Generated traceparent matches W3C 00-<32hex>-<16hex>-01 format and is unique per call")
    func traceParentFormatAndUniqueness() {
        var seen = Set<String>()
        for _ in 0 ..< 32 {
            let header = HCW3CTraceContext.makeTraceParent()
            #expect(HCW3CTraceContext.isValidTraceParent(header))
            #expect(header.hasPrefix("00-"))
            #expect(header.hasSuffix("-01"))
            #expect(header.count == 55)
            #expect(seen.insert(header).inserted)
        }

        // Reject invalid / all-zero traceparent strings
        #expect(!HCW3CTraceContext.isValidTraceParent(""))
        #expect(!HCW3CTraceContext.isValidTraceParent("01-4bf92f3577b34da6a3ce929d0e0e4736-00f067aa0ba902b7-01"))
        #expect(!HCW3CTraceContext.isValidTraceParent("00-00000000000000000000000000000000-00f067aa0ba902b7-01"))
        #expect(!HCW3CTraceContext.isValidTraceParent("00-4bf92f3577b34da6a3ce929d0e0e4736-0000000000000000-01"))
        #expect(!HCW3CTraceContext.isValidTraceParent("00-4BF92F3577B34DA6A3CE929D0E0E4736-00f067aa0ba902b7-01"))
        #expect(!HCW3CTraceContext.isValidTraceParent("00-4bf92f35-00f067aa-01"))
    }

    @Test("HappyClawAPIClient injects optional W3C traceparent only when enabled")
    func apiClientOptionalTraceParentInjection() async throws {
        let baseURL = try #require(URL(string: "https://trace.example.com"))
        let headers = HeaderBox()

        let transport = ClosureHTTPTransport { request in
            headers.append(request.value(forHTTPHeaderField: HCW3CTraceContext.headerName))
            let url = request.url ?? baseURL
            let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"initialized":true}"#.utf8), http)
        }

        // Disabled by default
        let defaultClient = HappyClawAPIClient(baseURL: baseURL, transport: transport)
        _ = try await defaultClient.authStatus()
        #expect(headers.last == nil)

        // Enabled via initializer
        let tracedClient = HappyClawAPIClient(baseURL: baseURL, transport: transport, enableTraceParent: true)
        _ = try await tracedClient.authStatus()
        let firstTrace = try #require(headers.last)
        #expect(HCW3CTraceContext.isValidTraceParent(firstTrace))
        #expect(firstTrace.hasSuffix("-01"))

        // Second request receives a fresh random traceparent
        _ = try await tracedClient.authStatus()
        let secondTrace = try #require(headers.last)
        #expect(HCW3CTraceContext.isValidTraceParent(secondTrace))
        #expect(secondTrace != firstTrace)

        // Can be toggled off at runtime
        await tracedClient.setTraceParentEnabled(false)
        _ = try await tracedClient.authStatus()
        #expect(headers.last == nil)
    }

    @Test("HappyClawAPIClient.fetchOriginalAttachment honors enableTraceParent")
    func fetchOriginalAttachmentHonorsTraceParent() async throws {
        let baseURL = try #require(URL(string: "https://trace.example.com"))
        let headers = HeaderBox()

        let transport = ClosureHTTPTransport { request in
            headers.append(request.value(forHTTPHeaderField: HCW3CTraceContext.headerName))
            let url = request.url ?? baseURL
            let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data([0x89, 0x50, 0x4E, 0x47]), http)
        }

        let defaultClient = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok", transport: transport)
        _ = try await defaultClient.fetchOriginalAttachment(chatJid: "web:main", messageId: "msg-1", index: 0)
        #expect(headers.last == nil)

        let tracedClient = HappyClawAPIClient(
            baseURL: baseURL,
            sessionToken: "tok",
            transport: transport,
            enableTraceParent: true
        )
        _ = try await tracedClient.fetchOriginalAttachment(chatJid: "web:main", messageId: "msg-1", index: 0)
        let trace = try #require(headers.last)
        #expect(HCW3CTraceContext.isValidTraceParent(trace))
    }
}
