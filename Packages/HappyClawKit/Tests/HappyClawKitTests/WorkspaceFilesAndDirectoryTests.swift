import Foundation
import Testing
@testable import HappyClawKit

@Suite("Workspace Files, Host Directory & Hydration Extensions", .serialized)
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

    @Test("Upload with agentId, host open-directory, host mkdir, and workspace custom_cwd/work_mode hit canonical HappyClaw routes")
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
            if path.contains("/files/open-directory") && method == "POST" {
                return (ok, Data(#"{"success":true}"#.utf8))
            }
            if path.hasSuffix("/files") && method == "GET" {
                return (ok, Data(#"{"files":[{"name":"README.md","path":"README.md","type":"file","size":128}]}"#.utf8))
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
        let listed = try await client.fetchWorkspaceFiles(workspaceJid: "web:proj", sessionId: "s1", subpath: "src")
        #expect(listed.first?.name == "README.md")

        _ = try await client.uploadWorkspaceFile(
            workspaceJid: "web:proj",
            fileName: "note.txt",
            data: Data("hello".utf8),
            mimeType: "text/plain",
            subpath: "src",
            sessionId: "s1"
        )
        try await client.openWorkspaceDirectoryOnHost(workspaceJid: "web:proj", sessionId: "s1", subpath: "src")

        let createdDir = try await client.createHostDirectory(parentPath: "/srv/projects", name: "new-dir")
        #expect(createdDir.path == "/srv/projects/new-dir")

        let createdWs = try await client.createWorkspace(name: "Project", executionMode: "host", customCwd: "/srv/projects/app", workMode: "multi")
        #expect(createdWs.customCwd == "/srv/projects/app")
        #expect(createdWs.workMode == "multi")

        try await client.updateWorkspace(jid: "web:proj", name: nil, workMode: "single")

        #expect(capturedRoutes.contains { $0.contains("GET /api/groups/web%3Aproj/files?agentId=s1&path=src") })
        #expect(capturedRoutes.contains { $0.contains("POST /api/groups/web%3Aproj/files?agentId=s1") })
        #expect(capturedRoutes.contains { $0.contains("POST /api/groups/web%3Aproj/files/open-directory?agentId=s1") })
        #expect(capturedRoutes.contains { $0 == "POST /api/browse/directories" })
    }

    @Test("StreamingStep decodes camelCase/snake_case flexibly with deterministic bitPattern IDs and safe running default")
    func streamStepsFlexibleDeterministicDecoding() throws {
        let raw = #"{"kind":"reasoning","timestamp":1700000,"status":"in_progress","tool_name":"Bash","detail":"running check"}"#
        let stepA = try JSONDecoder().decode(StreamingStep.self, from: Data(raw.utf8))
        let stepB = try JSONDecoder().decode(StreamingStep.self, from: Data(raw.utf8))
        #expect(stepA.kind == .thinking)
        #expect(stepA.status == .running)
        #expect(stepA.toolName == "Bash")
        #expect(stepA.resultPreview == "running check")
        #expect(stepA.id == stepB.id)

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
                let resp = HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(#"{"error":"Session not found"}"#.utf8))
            }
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
