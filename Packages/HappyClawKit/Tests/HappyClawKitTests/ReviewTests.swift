import Foundation
import Testing
@testable import HappyClawKit

@Suite("Batch 3 review API")
struct ReviewTests {
    private func makeClient() -> (HappyClawAPIClient, StubHTTPTransport) {
        let transport = StubHTTPTransport()
        let client = HappyClawAPIClient(
            baseURL: URL(string: "https://example.test/prefix")!,
            sessionToken: "secret",
            transport: transport,
            enableResponseCache: true
        )
        return (client, transport)
    }

    @Test func fileContractsAndFreshReads() async throws {
        let (client, transport) = makeClient()
        let path = "目录/a +?.md"
        let encoded = HappyClawAPIClient.encodedFilePath(path)
        #expect(!encoded.contains("/") && !encoded.contains("+") && !encoded.contains("="))
        let requests = WireRequestLog()
        transport.handler = { req in
            requests.append(req)
            return StubHTTPTransport.response(for: req, body: #"{"content":"原文","size":6,"success":true}"#)
        }
        #expect(try await client.fetchFileContent(workspaceJid: "web:w", sessionId: "s &1", path: path).content == "原文")
        try await client.saveFileContent(workspaceJid: "web:w", sessionId: "s &1", path: path, content: "修改")
        #expect(!requests.requests.isEmpty)
        for (req, _) in requests.requests {
            #expect(req.url!.path == "/prefix/api/groups/web:w/files/content/\(encoded)")
            #expect(URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems == [URLQueryItem(name: "agentId", value: "s &1")])
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
            if req.httpMethod == "GET" { #expect(req.value(forHTTPHeaderField: "Cache-Control") == "no-cache") }
        }
        transport.handler = { req in
            StubHTTPTransport.response(for: req, body: #"{"content":"新原文","size":9}"#)
        }
        #expect(try await client.fetchFileContent(workspaceJid: "web:w", sessionId: "s &1", path: path).content == "新原文")
    }

    @Test func downloadUsesAuthenticatedBinaryDataAndPropagatesErrors() async throws {
        let (client, transport) = makeClient()
        let requests = WireRequestLog()
        transport.handler = { req in
            requests.append(req)
            return StubHTTPTransport.response(for: req, data: Data([0, 1, 255]), contentType: "application/octet-stream")
        }
        #expect(try await client.downloadWorkspaceFile(workspaceJid: "w", sessionId: "s", path: "a.pdf") == Data([0, 1, 255]))
        #expect(!requests.requests.isEmpty)
        for (req, _) in requests.requests {
            #expect(req.url!.path.contains("/files/download/"))
            #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer secret")
        }
        transport.handler = { req in
            StubHTTPTransport.response(for: req, status: 403, body: #"{"error":"禁止下载"}"#)
        }
        do { _ = try await client.downloadWorkspaceFile(workspaceJid: "w", sessionId: "s", path: "a.pdf"); Issue.record("Expected failure") }
        catch { #expect(error.localizedDescription == "禁止下载") }
    }

    @Test func gitScopeRenameAndUnavailablePayload() async throws {
        let (client, transport) = makeClient()
        let requests = WireRequestLog()
        transport.handler = { req in
            requests.append(req)
            if req.url!.path.hasSuffix("/diff") {
                return StubHTTPTransport.response(for: req, body: #"{"state":"ok","diff":"@@ -1 +1 @@","binary":false,"truncated":true}"#)
            }
            return StubHTTPTransport.response(for: req, body: #"{"state":"unavailable","reason":"container_mode","message":"仅支持宿主机"}"#)
        }
        #expect(try await client.fetchGitStatus(workspaceJid: "w", sessionId: "s", scope: "branch").state == "unavailable")
        #expect(try await client.fetchGitDiff(workspaceJid: "w", sessionId: "s", file: GitReviewFile(path: "new name.ts", orig_path: "old.ts"), scope: "branch").truncated == true)
        #expect(!requests.requests.isEmpty)
        for (req, _) in requests.requests {
            let q = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)!.queryItems!
            #expect(q.contains(URLQueryItem(name: "scope", value: "branch")))
            if req.url!.path.hasSuffix("/diff") {
                #expect(q.contains(URLQueryItem(name: "path", value: "new name.ts")))
                #expect(q.contains(URLQueryItem(name: "orig_path", value: "old.ts")))
            }
        }
    }

    @Test func directoryAndDeleteContracts() async throws {
        let (client, transport) = makeClient()
        let requests1 = WireRequestLog()
        transport.handler = { req in
            requests1.append(req)
            return StubHTTPTransport.response(for: req, body: #"{"success":true}"#)
        }
        try await client.createWorkspaceDirectory(workspaceJid: "w", sessionId: "s", parent: "docs", name: "新目录")
        #expect(!requests1.requests.isEmpty)
        for (req, _) in requests1.requests {
            #expect(req.httpMethod == "POST" && req.url!.path.hasSuffix("/directories"))
        }

        let requests2 = WireRequestLog()
        transport.handler = { req in
            requests2.append(req)
            return StubHTTPTransport.response(for: req, body: #"{"success":true}"#)
        }
        try await client.deleteWorkspaceFile(workspaceJid: "w", sessionId: "s", path: "docs/a.md")
        #expect(!requests2.requests.isEmpty)
        for (req, _) in requests2.requests {
            #expect(req.httpMethod == "DELETE" && req.url!.path.hasSuffix("/files/" + HappyClawAPIClient.encodedFilePath("docs/a.md")))
        }
    }
}
