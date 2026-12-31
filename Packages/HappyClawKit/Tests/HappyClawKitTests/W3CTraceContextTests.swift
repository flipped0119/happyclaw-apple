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

    @Test("Independent HappyClawAPIClient request paths honor enableTraceParent (audio, file size, conditional download, chunked upload)")
    func independentRequestPathsHonorTraceParent() async throws {
        let baseURL = try #require(URL(string: "https://trace.example.com"))
        let headers = HeaderBox()

        let transport = ClosureHTTPTransport { request in
            headers.append(request.value(forHTTPHeaderField: HCW3CTraceContext.headerName))
            let url = request.url ?? baseURL
            let path = url.path
            if path.contains("/api/audio/transcribe") {
                let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"text":"hello"}"#.utf8), http)
            }
            if request.value(forHTTPHeaderField: "Range") == "bytes=0-0" {
                let http = HTTPURLResponse(
                    url: url,
                    statusCode: 206,
                    httpVersion: nil,
                    headerFields: ["Content-Range": "bytes 0-0/12"]
                )!
                return (Data([0x01]), http)
            }
            if path.contains("/attachments/chunk/finish") {
                let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"ref":"att-chunk-1","mimeType":"application/octet-stream","size":1}"#.utf8), http)
            }
            if path.contains("/attachments/chunk") {
                let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"size":1}"#.utf8), http)
            }
            let http = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "\"v1\""])!
            return (Data("file-bytes".utf8), http)
        }

        // Disabled by default across all independent paths
        let disabledClient = HappyClawAPIClient(baseURL: baseURL, sessionToken: "tok", transport: transport)
        _ = try await disabledClient.transcribeAudioOnServer(wavData: Data([0x52, 0x49]))
        #expect(headers.last == nil)
        _ = try await disabledClient.workspaceFileSize(workspaceJid: "web:main", path: "README.md")
        #expect(headers.last == nil)
        _ = try await disabledClient.fetchAttachmentRef("att-1", ifNoneMatch: nil)
        #expect(headers.last == nil)
        _ = try await disabledClient.uploadAttachmentChunked(data: Data([0x01]), filename: "a.bin", mimeType: "application/octet-stream")
        #expect(headers.last == nil)

        // Enabled injects valid traceparent across all independent paths
        let tracedClient = HappyClawAPIClient(
            baseURL: baseURL,
            sessionToken: "tok",
            transport: transport,
            enableTraceParent: true
        )
        _ = try await tracedClient.transcribeAudioOnServer(wavData: Data([0x52, 0x49]))
        #expect(HCW3CTraceContext.isValidTraceParent(try #require(headers.last)))
        _ = try await tracedClient.workspaceFileSize(workspaceJid: "web:main", path: "README.md")
        #expect(HCW3CTraceContext.isValidTraceParent(try #require(headers.last)))
        _ = try await tracedClient.fetchAttachmentRef("att-1", ifNoneMatch: nil)
        #expect(HCW3CTraceContext.isValidTraceParent(try #require(headers.last)))
        _ = try await tracedClient.uploadAttachmentChunked(data: Data([0x01]), filename: "a.bin", mimeType: "application/octet-stream")
        #expect(HCW3CTraceContext.isValidTraceParent(try #require(headers.last)))
    }
}
