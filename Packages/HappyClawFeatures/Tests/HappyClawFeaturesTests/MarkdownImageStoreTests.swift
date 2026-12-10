import Foundation
import Testing
@testable import HappyClawFeatures

struct MarkdownImageStoreTests {
    private func response(_ url: String, status: Int = 200, type: String? = "image/png",
                          length: Int? = nil) -> HTTPURLResponse {
        var headers: [String: String] = [:]
        if let type { headers["Content-Type"] = type }
        if let length { headers["Content-Length"] = String(length) }
        return HTTPURLResponse(url: URL(string: url)!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    }

    @Test func httpsImageResponseIsAccepted() {
        #expect(MarkdownImageStore.acceptsRemoteResponse(response("https://example.com/a.png", length: 1024)))
        #expect(MarkdownImageStore.acceptsRemoteResponse(response("https://example.com/a.png")), "unknown length streams under the cap")
    }

    @Test func nonImageErrorAndCleartextResponsesAreRefused() {
        #expect(!MarkdownImageStore.acceptsRemoteResponse(response("https://example.com/a", type: "text/html")))
        #expect(!MarkdownImageStore.acceptsRemoteResponse(response("https://example.com/a.png", type: nil)))
        #expect(!MarkdownImageStore.acceptsRemoteResponse(response("https://example.com/a.png", status: 404)))
        #expect(!MarkdownImageStore.acceptsRemoteResponse(response("http://example.com/a.png")))
    }

    @Test func declaredLengthOverLimitIsRefused() {
        #expect(!MarkdownImageStore.acceptsRemoteResponse(
            response("https://example.com/a.png", length: MarkdownImageStore.byteLimit + 1)))
    }

    @Test func redirectsStayOnHTTPSAndAreBounded() {
        #expect(MarkdownImageStore.allowsRemoteRedirect(to: URL(string: "https://cdn.example.com/a.png"), count: 1))
        #expect(!MarkdownImageStore.allowsRemoteRedirect(to: URL(string: "http://cdn.example.com/a.png"), count: 1))
        #expect(!MarkdownImageStore.allowsRemoteRedirect(to: URL(string: "https://cdn.example.com/a.png"), count: 6))
        #expect(!MarkdownImageStore.allowsRemoteRedirect(to: nil, count: 1))
    }
}
