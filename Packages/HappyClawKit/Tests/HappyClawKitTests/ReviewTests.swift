import Foundation
import Testing
@testable import HappyClawKit

private final class ReviewProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status, data) = Self.handler?(request) ?? (500, Data())
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
@Suite("Batch 3 review API", .serialized)
struct ReviewTests {
    func client() -> HappyClawAPIClient {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [ReviewProtocol.self]
        return HappyClawAPIClient(baseURL: URL(string: "https://example.test/prefix")!, sessionToken: "secret", session: URLSession(configuration: config), enableResponseCache: true)
    }
    @Test func fileContractsAndFreshReads() async throws {
        let client = client(), path = "目录/a +?.md"
        let encoded = HappyClawAPIClient.encodedFilePath(path)
        #expect(!encoded.contains("/") && !encoded.contains("+") && !encoded.contains("="))
        let requests1 = WireRequestLog()
        let validate1: (URLRequest) -> (Int, Data) = { req in
            #expect(req.url!.path == "/prefix/api/groups/web:w/files/content/\(encoded)")
            #expect(URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems == [URLQueryItem(name: "agentId", value: "s &1")])
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
            if req.httpMethod == "GET" { #expect(req.value(forHTTPHeaderField: "Cache-Control") == "no-cache") }
            return (200, Data(#"{"content":"原文","size":6,"success":true}"#.utf8))
        }
        defer {
            #expect(!requests1.requests.isEmpty)
            for (req, _) in requests1.requests { _ = validate1(req) }
        }
        ReviewProtocol.handler = { req in
            requests1.append(req)

            if req.httpMethod == "GET" {  }
            return (200, Data(#"{"content":"原文","size":6,"success":true}"#.utf8))
        }
        defer { ReviewProtocol.handler = nil }
        #expect(try await client.fetchFileContent(workspaceJid: "web:w", sessionId: "s &1", path: path).content == "原文")
        try await client.saveFileContent(workspaceJid: "web:w", sessionId: "s &1", path: path, content: "修改")
        ReviewProtocol.handler = { _ in (200, Data(#"{"content":"新原文","size":9}"#.utf8)) }
        #expect(try await client.fetchFileContent(workspaceJid: "web:w", sessionId: "s &1", path: path).content == "新原文")
    }
    @Test func downloadUsesAuthenticatedBinaryDataAndPropagatesErrors() async throws {
        let client = client()
        let requests2 = WireRequestLog()
        let validate2: (URLRequest) -> (Int, Data) = { req in
            #expect(req.url!.path.contains("/files/download/"))
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
            return (200, Data([0, 1, 255]))
        }
        defer {
            #expect(!requests2.requests.isEmpty)
            for (req, _) in requests2.requests { _ = validate2(req) }
        }
        ReviewProtocol.handler = { req in
            requests2.append(req)

            return (200, Data([0, 1, 255]))
        }
        defer { ReviewProtocol.handler = nil }
        #expect(try await client.downloadWorkspaceFile(workspaceJid: "w", sessionId: "s", path: "a.pdf") == Data([0, 1, 255]))
        ReviewProtocol.handler = { _ in (403, Data(#"{"error":"禁止下载"}"#.utf8)) }
        do { _ = try await client.downloadWorkspaceFile(workspaceJid: "w", sessionId: "s", path: "a.pdf"); Issue.record("Expected failure") }
        catch { #expect(error.localizedDescription == "禁止下载") }
    }
    @Test func gitScopeRenameAndUnavailablePayload() async throws {
        let client = client()
        let requests3 = WireRequestLog()
        let validate3: (URLRequest) -> (Int, Data) = { req in
            let q = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!.queryItems!
            #expect(q.contains(URLQueryItem(name: "scope", value: "branch")))
            if req.url!.path.hasSuffix("/diff") {
                #expect(q.contains(URLQueryItem(name: "path", value: "new name.ts")))
                #expect(q.contains(URLQueryItem(name: "orig_path", value: "old.ts")))
                return (200, Data(#"{"state":"ok","diff":"@@ -1 +1 @@","binary":false,"truncated":true}"#.utf8))
            }
            return (200, Data(#"{"state":"unavailable","reason":"container_mode","message":"仅支持宿主机"}"#.utf8))
        }
        defer {
            #expect(!requests3.requests.isEmpty)
            for (req, _) in requests3.requests { _ = validate3(req) }
        }
        ReviewProtocol.handler = { req in
            requests3.append(req)
            let q = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!.queryItems!

            if req.url!.path.hasSuffix("/diff") {

                return (200, Data(#"{"state":"ok","diff":"@@ -1 +1 @@","binary":false,"truncated":true}"#.utf8))
            }
            return (200, Data(#"{"state":"unavailable","reason":"container_mode","message":"仅支持宿主机"}"#.utf8))
        }
        defer { ReviewProtocol.handler = nil }
        #expect(try await client.fetchGitStatus(workspaceJid: "w", sessionId: "s", scope: "branch").state == "unavailable")
        #expect(try await client.fetchGitDiff(workspaceJid: "w", sessionId: "s", file: GitReviewFile(path: "new name.ts", orig_path: "old.ts"), scope: "branch").truncated == true)
    }
    @Test func directoryAndDeleteContracts() async throws {
        let client = client()
        let requests4 = WireRequestLog()
        let validate4: (URLRequest) -> (Int, Data) = { req in
            #expect(req.httpMethod == "POST" && req.url!.path.hasSuffix("/directories"))
            return (200, Data(#"{"success":true}"#.utf8))
        }
        defer {
            #expect(!requests4.requests.isEmpty)
            for (req, _) in requests4.requests { _ = validate4(req) }
        }
        ReviewProtocol.handler = { req in
            requests4.append(req)

            return (200, Data(#"{"success":true}"#.utf8))
        }
        defer { ReviewProtocol.handler = nil }
        try await client.createWorkspaceDirectory(workspaceJid: "w", sessionId: "s", parent: "docs", name: "新目录")
        let requests5 = WireRequestLog()
        let validate5: (URLRequest) -> (Int, Data) = { req in
            #expect(req.httpMethod == "DELETE" && req.url!.path.hasSuffix("/files/" + HappyClawAPIClient.encodedFilePath("docs/a.md")))
            return (200, Data(#"{"success":true}"#.utf8))
        }
        defer {
            #expect(!requests5.requests.isEmpty)
            for (req, _) in requests5.requests { _ = validate5(req) }
        }
        ReviewProtocol.handler = { req in
            requests5.append(req)

            return (200, Data(#"{"success":true}"#.utf8))
        }
        try await client.deleteWorkspaceFile(workspaceJid: "w", sessionId: "s", path: "docs/a.md")
    }
}
