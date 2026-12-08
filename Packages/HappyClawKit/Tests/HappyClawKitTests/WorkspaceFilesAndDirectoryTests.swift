import Foundation
import Testing
@testable import HappyClawKit

@Suite("Workspace Files, Host Directory & Hydration Extensions")
struct WorkspaceFilesAndDirectoryTests {
    private let transport = StubHTTPTransport()

    private func makeClient() -> HappyClawAPIClient {
        HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            transport: transport
        )
    }

    @Test("Upload with agentId, host open-directory, and workspace custom_cwd/work_mode hit canonical HappyClaw routes")
    func workspaceFilesAndHostEndpoints() async throws {
        let capturedRoutes = LockedBox<[String]>([])

        transport.handler = { req in
            let method = req.httpMethod ?? "GET"
            let rawPath = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? (req.url?.path ?? "")
            let path = req.url?.path ?? ""
            let query = req.url?.query ?? ""
            capturedRoutes.withLock { $0.append("\(method) \(rawPath)\(query.isEmpty ? "" : "?\(query)")") }

            if path.contains("/files/open-directory") && method == "POST" {
                return StubHTTPTransport.response(for: req, body: #"{"success":true}"#)
            }
            if path.hasSuffix("/files") && method == "GET" {
                return StubHTTPTransport.response(for: req, body: #"{"files":[{"name":"README.md","path":"README.md","type":"file","size":128}]}"#)
            }
            if path == "/api/groups" && method == "POST" {
                return StubHTTPTransport.response(for: req, body: #"{"success":true,"jid":"web:proj","group":{"name":"Project","folder":"proj","execution_mode":"host","work_mode":"multi","custom_cwd":"/srv/projects/app"}}"#)
            }
            if path.hasPrefix("/api/groups/") && method == "PATCH" {
                return StubHTTPTransport.response(for: req, body: #"{"success":true}"#)
            }
            return StubHTTPTransport.response(for: req, body: "{}")
        }

        let client = makeClient()
        let listed = try await client.fetchFiles(workspaceJid: "web:proj", sessionId: "s1", subpath: "src")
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

        let createdWs = try await client.createWorkspace(name: "Project", executionMode: "host", customCwd: "/srv/projects/app", workMode: "multi")
        #expect(createdWs.customCwd == "/srv/projects/app")
        #expect(createdWs.workMode == "multi")

        try await client.updateWorkspace(jid: "web:proj", name: nil, workMode: "single")

        let routes = capturedRoutes.value
        #expect(routes.contains { $0.contains("GET /api/groups/web%3Aproj/files?agentId=s1&path=src") })
        #expect(routes.contains { $0.contains("POST /api/groups/web%3Aproj/files?agentId=s1") })
        #expect(routes.contains { $0.contains("POST /api/groups/web%3Aproj/files/open-directory?agentId=s1") })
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
        let step = LockedBox(0)
        transport.handler = { req in
            let current = step.withLock { $0 += 1; return $0 }
            if current == 1 {
                return StubHTTPTransport.response(for: req, status: 404, body: #"{"error":"Session not found"}"#)
            }
            return StubHTTPTransport.response(for: req, status: 404, body: "404 Not Found", contentType: "text/plain")
        }

        let client = makeClient()
        do {
            _ = try await client.fetchSessionHydration(workspaceJid: "web:proj", sessionId: "deleted-sid")
            Issue.record("Expected 404")
        } catch HappyClawAPIError.serverError(let status, _, _, _, _) {
            #expect(status == 404)
        }
        #expect(await client.isSessionHydrationUnsupported() == false)

        do {
            _ = try await client.fetchSessionHydration(workspaceJid: "web:proj", sessionId: "other-sid")
            Issue.record("Expected 404")
        } catch HappyClawAPIError.serverError(let status, _, _, _, _) {
            #expect(status == 404)
        }
        #expect(await client.isSessionHydrationUnsupported() == true)
    }

    @Test("Workspace root file operations omit agentId when sessionId is nil or empty, and match consistently when set")
    func workspaceFilesAndReviewRootConsistency() async throws {
        let capturedURLs = LockedBox<[(method: String, url: URL)]>([])

        transport.handler = { req in
            let url = req.url!
            capturedURLs.withLock { $0.append((req.httpMethod ?? "GET", url)) }
            let path = url.path
            if path.contains("/files/content/") {
                return StubHTTPTransport.response(for: req, body: #"{"content":"hello","size":5}"#)
            }
            if path.contains("/files/download/") {
                return StubHTTPTransport.response(for: req, data: Data("bytes".utf8), contentType: "application/octet-stream")
            }
            if path.hasSuffix("/files") && req.httpMethod == "GET" {
                return StubHTTPTransport.response(for: req, body: #"{"files":[{"name":"a.md","path":"a.md","type":"file","size":5}]}"#)
            }
            if path.hasSuffix("/git/status") {
                return StubHTTPTransport.response(for: req, body: #"{"state":"clean","files":[]}"#)
            }
            return StubHTTPTransport.response(for: req, body: #"{"success":true}"#)
        }

        let client = makeClient()

        // 1. sessionId == nil -> zero agentId query parameter across list, delete, mkdir, content, download, git
        _ = try await client.fetchFiles(workspaceJid: "web:proj", sessionId: nil, subpath: "docs")
        try await client.deleteWorkspaceFile(workspaceJid: "web:proj", sessionId: nil, path: "docs/a.md")
        try await client.createWorkspaceDirectory(workspaceJid: "web:proj", sessionId: nil, parent: "docs", name: "sub")
        _ = try await client.fetchFileContent(workspaceJid: "web:proj", sessionId: nil, path: "docs/a.md")
        _ = try await client.downloadWorkspaceFile(workspaceJid: "web:proj", sessionId: nil, path: "docs/a.md")
        _ = try await client.fetchGitStatus(workspaceJid: "web:proj", sessionId: nil, scope: "working")

        // 2. sessionId == "" -> also never sends empty agentId=
        _ = try await client.fetchFiles(workspaceJid: "web:proj", sessionId: "", subpath: "")
        try await client.deleteWorkspaceFile(workspaceJid: "web:proj", sessionId: "", path: "a.md")

        for entry in capturedURLs.value {
            let items = URLComponents(url: entry.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            #expect(items.contains(where: { $0.name == "agentId" }) == false, "Unexpected agentId in \(entry.method) \(entry.url.absoluteString)")
        }

        // 3. sessionId == "s-wt-1" -> list, delete, and mkdir all carry the exact same agentId
        capturedURLs.withLock { $0.removeAll() }
        _ = try await client.fetchFiles(workspaceJid: "web:proj", sessionId: "s-wt-1", subpath: "docs")
        try await client.deleteWorkspaceFile(workspaceJid: "web:proj", sessionId: "s-wt-1", path: "docs/a.md")
        try await client.createWorkspaceDirectory(workspaceJid: "web:proj", sessionId: "s-wt-1", parent: "docs", name: "sub")

        let wtEntries = capturedURLs.value
        #expect(wtEntries.count == 3)
        for entry in wtEntries {
            let items = URLComponents(url: entry.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let agentIds = items.filter { $0.name == "agentId" }.map(\.value)
            #expect(agentIds == ["s-wt-1"], "Mismatched agentId in \(entry.method) \(entry.url.absoluteString)")
        }
    }
}
