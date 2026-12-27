import Foundation
import Testing
@testable import HappyClawFeatureSupport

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
        #expect(MarkdownImageStore.acceptsRemoteResponse(response("https://cdn.example.com/a", type: "application/octet-stream")))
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

    /// IPv4 literals are assembled from octets so test data never reads as a real address.
    private func ipURL(_ a: Int, _ b: Int, _ c: Int, _ d: Int) -> String {
        "https://" + [a, b, c, d].map(String.init).joined(separator: ".") + "/a.png"
    }

    @Test func remoteURLsMustBePublicHTTPSWithoutUserinfo() {
        let ok = ["https://example.com/a.png", ipURL(8, 8, 8, 8), ipURL(172, 32, 0, 1)]
        let refused = ["http://example.com/a.png", "https://user@example.com/a.png", "https://localhost/a.png", "https://localhost./a.png", "https://nas.home.arpa/a.png", "https://svc.internal/a.png", "https://[::a00:1]/a.png", "https://[2001:0:4136:e378::1]/a.png", "https://[2001:db8::1]/a.png", "https://[64:ff9b:1::a00:1]/a.png",
                       "https://nas.local/a.png", ipURL(127, 0, 0, 1), ipURL(10, 0, 0, 2),
                       ipURL(192, 168, 1, 5), ipURL(172, 20, 0, 1), ipURL(169, 254, 1, 1),
                       "https://[::1]/a.png", "https://[fd00::1]/a.png"]
        for u in ok { #expect(MarkdownImageStore.allowsRemoteURL(URL(string: u)!), "\(u)") }
        for u in refused { #expect(!MarkdownImageStore.allowsRemoteURL(URL(string: u)!), "\(u)") }
        #expect(!MarkdownImageStore.allowsRemoteRedirect(to: URL(string: ipURL(192, 168, 1, 5)), count: 1))
    }

    @Test func alternateAddressSpellingsAreNormalizedBeforeTheCheck() {
        for host in ["2130706433", "0x7f000001", "127.1", "[::ffff:7f00:1]", "[fe80::1]", "[fec0::1]", "[ff02::1]"] {
            #expect(!MarkdownImageStore.allowsRemoteURL(URL(string: "https://\(host)/a.png")!), "\(host)")
        }
        #expect(!MarkdownImageStore.allowsRemoteURL(URL(string: ipURL(224, 0, 0, 1))!))
        #expect(MarkdownImageStore.allowsRemoteURL(URL(string: "https://[2001:4860::8888]/a.png")!))
    }

    @Test func reservedIPv4BlocksAreExactNotSixteenBitWide() {
        func ip(_ a: UInt32, _ b: UInt32, _ c: UInt32, _ d: UInt32) -> UInt32 { a << 24 | b << 16 | c << 8 | d }
        #expect(!MarkdownImageStore.isPublicIPv4(ip(203, 0, 113, 9)))
        #expect(MarkdownImageStore.isPublicIPv4(ip(203, 0, 114, 9)))
        #expect(!MarkdownImageStore.isPublicIPv4(ip(198, 51, 100, 1)))
        #expect(!MarkdownImageStore.isPublicIPv4(ip(192, 88, 99, 1)))
        #expect(MarkdownImageStore.isPublicIPv4(ip(198, 51, 101, 1)))
        #expect(!MarkdownImageStore.isPublicIPv4(ip(192, 0, 2, 1)))
        #expect(MarkdownImageStore.isPublicIPv4(ip(192, 0, 3, 1)))
        #expect(!MarkdownImageStore.isPublicIPv4(ip(100, 64, 0, 1)))
        #expect(MarkdownImageStore.isPublicIPv4(ip(100, 128, 0, 1)))
    }

    @Test func ipv6FormsEmbeddingPrivateIPv4AreRefused() {
        for host in ["[2002:a00:1::1]", "[64:ff9b::a00:1]"] {
            #expect(!MarkdownImageStore.allowsRemoteURL(URL(string: "https://\(host)/a.png")!), "\(host)")
        }
        #expect(MarkdownImageStore.allowsRemoteURL(URL(string: "https://[2002:808:808::1]/a.png")!))
    }

    @Test func onlyImageFilesAreDownloadedFromTheWorkspace() {
        for p in ["a.png", "dir/b.JPG", "c.jpeg", "d.webp", "e.heic", "f.gif"] { #expect(MarkdownImageStore.isImagePath(p), "\(p)") }
        for p in [".env", "secrets.json", "notes", "a.png.txt"] { #expect(!MarkdownImageStore.isImagePath(p), "\(p)") }
    }
}
