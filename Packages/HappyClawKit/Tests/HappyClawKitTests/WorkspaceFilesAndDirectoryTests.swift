import Foundation
import Testing
@testable import HappyClawKit

@Suite("Workspace Files & Host Directory API", .serialized)
struct WorkspaceFilesAndDirectoryTests {
    final class MockProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            guard let handler = Self.handler else {
                client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
                return
            }
            do {
                let (resp, data) = try handler(request)
                client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    private func makeClient() -> HappyClawAPIClient {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [MockProtocol.self]
        return HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            session: URLSession(configuration: cfg)
        )
    }

    @Test("HCBase64URL matches Node base64url without padding for nested and Unicode paths")
    func base64URLEncodingMatchesNodeContract() {
        #expect(HCBase64URL.encode("README.md") == "UkVBRE1FLm1k")
        #expect(HCBase64URL.encode("docs/设计 方案.md").contains("+") == false)
        #expect(HCBase64URL.encode("docs/设计 方案.md").contains("/") == false)
        #expect(HCBase64URL.encode("docs/设计 方案.md").contains("=") == false)
        // Verify exact round-trip back to UTF-8
        let encoded = HCBase64URL.encode("src/a+b/中文?test.swift")
        var padded = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while padded.count % 4 != 0 { padded.append("=") }
        let decoded = Data(base64Encoded: padded).flatMap { String(data: $0, encoding: .utf8) }
        #expect(decoded == "src/a+b/中文?test.swift")
    }

    @Test("Workspace file CRUD, preview, host open-directory, and host directory browsing hit canonical HappyClaw routes")
    func workspaceFilesAndHostDirectoryEndpoints() async throws {
        defer { MockProtocol.handler = nil }
        var capturedRoutes: [String] = []

        MockProtocol.handler = { req in
            let method = req.httpMethod ?? "GET"
            let rawPath = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? (req.url?.path ?? "")
            let path = req.url?.path ?? ""
            let query = req.url?.query ?? ""
            capturedRoutes.append("\(method) \(rawPath)\(query.isEmpty ? "" : "?\(query)")")

            let ok = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            if path.contains("/files/content/") && method == "GET" {
                return (ok, Data(#"{"content":"print(\"hello\")","size":14}"#.utf8))
            }
            if path.contains("/files/content/") && method == "PUT" {
                return (ok, Data(#"{"success":true}"#.utf8))
            }
            if path.contains("/files/preview/") && method == "GET" {
                let pngResp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!
                return (pngResp, Data([0x89, 0x50, 0x4E, 0x47]))
            }
            if path.hasSuffix("/directories") && path.contains("/groups/") && method == "POST" {
                return (ok, Data(#"{"success":true}"#.utf8))
            }
            if path.contains("/files/open-directory") && method == "POST" {
                return (ok, Data(#"{"success":true}"#.utf8))
            }
            if path.contains("/files/") && method == "DELETE" {
                return (ok, Data(#"{"success":true}"#.utf8))
            }
            if path == "/api/browse/directories" && method == "GET" {
                return (ok, Data(#"{"currentPath":"/srv/projects","parentPath":"/srv","hasAllowlist":true,"directories":[{"name":"app","path":"/srv/projects/app","hasChildren":true}]}"#.utf8))
            }
            if path == "/api/browse/directories" && method == "POST" {
                return (ok, Data(#"{"path":"/srv/projects/new-dir","name":"new-dir"}"#.utf8))
            }
            if path == "/api/groups" && method == "POST" {
                return (ok, Data(#"{"success":true,"jid":"web:proj","group":{"name":"Project","folder":"proj","execution_mode":"host","work_mode":"multi","custom_cwd":"/srv/projects/app"}}"#.utf8))
            }
            if path.hasPrefix("/api/groups/") && method == "PATCH" {
                return (ok, Data(#"{"success":true}"#.utf8))
            }
            return (ok, Data("{}".utf8))
        }

        let client = makeClient()
        let content = try await client.fetchWorkspaceFileContent(workspaceJid: "web:proj", sessionId: "s1", relativePath: "src/main.swift")
        #expect(content.content == #"print("hello")"#)
        #expect(content.size == 14)

        try await client.saveWorkspaceFileContent(workspaceJid: "web:proj", sessionId: "s1", relativePath: "src/main.swift", content: "let x = 1")
        let preview = try await client.fetchWorkspaceFilePreviewData(workspaceJid: "web:proj", sessionId: "s1", relativePath: "img.png")
        #expect(preview.data == Data([0x89, 0x50, 0x4E, 0x47]))
        #expect(preview.contentType == "image/png")

        try await client.createWorkspaceDirectory(workspaceJid: "web:proj", sessionId: "s1", parentPath: "src", name: "components")
        _ = try await client.uploadWorkspaceFile(
            workspaceJid: "web:proj",
            fileName: "note.txt",
            data: Data("hello".utf8),
            mimeType: "text/plain",
            subpath: "src",
            sessionId: "s1"
        )
        try await client.deleteWorkspaceFile(workspaceJid: "web:proj", sessionId: "s1", relativePath: "src/old.swift")
        try await client.openWorkspaceDirectoryOnHost(workspaceJid: "web:proj", sessionId: "s1", subpath: "src")

        let listing = try await client.browseHostDirectoryTree(path: "/srv/projects")
        #expect(listing.currentPath == "/srv/projects")
        #expect(listing.parentPath == "/srv")
        #expect(listing.directories.first?.name == "app")

        let createdDir = try await client.createHostDirectory(parentPath: "/srv/projects", name: "new-dir")
        #expect(createdDir.path == "/srv/projects/new-dir")

        let createdWs = try await client.createWorkspace(name: "Project", executionMode: "host", customCwd: "/srv/projects/app", workMode: "multi")
        #expect(createdWs.customCwd == "/srv/projects/app")
        #expect(createdWs.workMode == "multi")

        try await client.updateWorkspace(jid: "web:proj", name: nil, workMode: "single")

        #expect(capturedRoutes.contains { $0.contains("GET /api/groups/web%3Aproj/files/content/\(HCBase64URL.encode("src/main.swift"))?agentId=s1") })
        #expect(capturedRoutes.contains { $0.contains("PUT /api/groups/web%3Aproj/files/content/\(HCBase64URL.encode("src/main.swift"))?agentId=s1") })
        #expect(capturedRoutes.contains { $0.contains("POST /api/groups/web%3Aproj/files?agentId=s1") })
        #expect(capturedRoutes.contains { $0.contains("DELETE /api/groups/web%3Aproj/files/\(HCBase64URL.encode("src/old.swift"))?agentId=s1") })
        #expect(capturedRoutes.contains { $0.contains("POST /api/groups/web%3Aproj/directories?agentId=s1") })
        #expect(capturedRoutes.contains { $0.contains("POST /api/groups/web%3Aproj/files/open-directory?agentId=s1") })
        #expect(capturedRoutes.contains { $0 == "GET /api/browse/directories?path=/srv/projects" })
    }

    @Test("StreamingStep decodes camelCase/snake_case flexibly with deterministic fallback IDs and safe running default")
    func streamStepsFlexibleDeterministicDecoding() throws {
        let raw = #"{"kind":"reasoning","timestamp":1700000,"status":"in_progress","tool_name":"Bash","detail":"running check"}"#
        let stepA = try JSONDecoder().decode(StreamingStep.self, from: Data(raw.utf8))
        let stepB = try JSONDecoder().decode(StreamingStep.self, from: Data(raw.utf8))
        #expect(stepA.kind == .thinking)
        #expect(stepA.status == .running)
        #expect(stepA.toolName == "Bash")
        #expect(stepA.resultPreview == "running check")
        #expect(stepA.id == stepB.id) // Deterministic ID prevents SwiftUI ForEach diff jitter

        let errRaw = #"{"kind":"tool","at":42,"is_error":true,"tool_use_id":"tu-9"}"#
        let errStep = try JSONDecoder().decode(StreamingStep.self, from: Data(errRaw.utf8))
        #expect(errStep.id == "tu-9")
        #expect(errStep.status == .error)
    }

    @Test("fetchSessionHydration preserves /hydrate support on resource 404 and disables only on missing-route 404")
    func sessionHydration404DistinguishesResourceVsRoute() async throws {
        defer { MockProtocol.handler = nil }
        var step = 0
        MockProtocol.handler = { req in
            step += 1
            if step == 1 {
                // Resource 404 ("Session not found") MUST NOT disable `/hydrate` for other sessions.
                let resp = HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(#"{"error":"Session not found"}"#.utf8))
            }
            // Route 404 ("Not Found") marks `/hydrate` unsupported on legacy servers.
            let resp = HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: ["Content-Type": "text/plain"])!
            return (resp, Data("404 Not Found".utf8))
        }

        let client = makeClient()
        do {
            _ = try await client.fetchSessionHydration(workspaceJid: "web:proj", sessionId: "deleted-sid")
            Issue.record("Expected 404")
        } catch HappyClawAPIError.serverError(let status, _, _) {
            #expect(status == 404)
        }
        #expect(await client.isSessionHydrationUnsupported() == false)

        do {
            _ = try await client.fetchSessionHydration(workspaceJid: "web:proj", sessionId: "other-sid")
            Issue.record("Expected 404")
        } catch HappyClawAPIError.serverError(let status, _, _) {
            #expect(status == 404)
        }
        #expect(await client.isSessionHydrationUnsupported() == true)
    }
}
