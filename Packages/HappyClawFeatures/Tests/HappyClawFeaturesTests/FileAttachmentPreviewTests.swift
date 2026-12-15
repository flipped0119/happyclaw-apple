import Foundation
import Testing
import HappyClawCore
import HappyClawDemo
import HappyClawKit
@testable import HappyClawFeatures

private final class FileAttachmentCredentials: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

private final class CapturedRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [URLRequest] = []
    func append(_ req: URLRequest) { lock.withLock { items.append(req) } }
    var all: [URLRequest] { lock.withLock { items } }
}

@Suite("File attachment target, download, and structured preview")
@MainActor
struct FileAttachmentPreviewTests {
    private let transport = StubHTTPTransport()

    private func makeStore() -> AppStore {
        let defaults = TestDefaults.suite(named: "file-att-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let store = AppStore(
            keychain: FileAttachmentCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("file-att-\(UUID())"),
            autoRestore: false,
            enableWebSocket: false
        )
        store.activateIdentity(serverURL: "https://files.example", username: "alice")
        store.currentUser = UserPublic(id: "alice", username: "alice")
        store.apiClient = store.makeAPIClient(baseURL: URL(string: "https://files.example")!, sessionToken: "tok")
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:ws-active"
        store.selectedSessionId = "session-active"
        return store
    }

    @Test("WorkspaceReviewTarget prefers attachment agentId over chatJid and active session")
    func targetPrefersAttachmentAgentId() throws {
        let generation = UUID()
        let attachment = MessageAttachment(
            type: "file",
            data: "",
            mimeType: "application/pdf",
            name: "report.pdf",
            path: "/workspace/group/output/report.pdf",
            size: 4096,
            agentId: "worktree-feature"
        )

        let target = try #require(WorkspaceReviewTarget.forFileAttachment(
            attachment,
            chatJid: "web:ws-msg#agent:session-msg",
            generation: generation,
            fallbackWorkspaceJid: "web:ws-active",
            fallbackSessionId: "session-active"
        ))
        #expect(target.workspaceJid == "web:ws-msg")
        #expect(target.sessionId == "worktree-feature")
        #expect(target.path == "output/report.pdf")
        #expect(target.generation == generation)
    }

    @Test("WorkspaceReviewTarget falls back from chatJid session to active session and rejects traversal")
    func targetFallbacksAndTraversalGuard() throws {
        let generation = UUID()
        let noAgent = MessageAttachment(
            type: "file",
            data: "",
            mimeType: "text/csv",
            name: "data.csv",
            path: "./exports/2026-12-15T10:30:00.csv",
            size: 256
        )
        let fromChatJid = try #require(WorkspaceReviewTarget.forFileAttachment(
            noAgent,
            chatJid: "web:ws-msg#agent:session-msg",
            generation: generation,
            fallbackWorkspaceJid: "web:ws-active",
            fallbackSessionId: "session-active"
        ))
        #expect(fromChatJid.workspaceJid == "web:ws-msg")
        #expect(fromChatJid.sessionId == "session-msg")
        #expect(fromChatJid.path == "exports/2026-12-15T10:30:00.csv")

        let fromFallback = try #require(WorkspaceReviewTarget.forFileAttachment(
            noAgent,
            chatJid: "web:ws-only",
            generation: generation,
            fallbackWorkspaceJid: "web:ws-active",
            fallbackSessionId: "session-active"
        ))
        #expect(fromFallback.workspaceJid == "web:ws-only")
        #expect(fromFallback.sessionId == "session-active")

        let traversal = MessageAttachment(type: "file", data: "", mimeType: nil, name: "bad", path: "../../etc/passwd")
        #expect(WorkspaceReviewTarget.forFileAttachment(
            traversal,
            chatJid: "web:ws-msg#agent:s",
            generation: generation,
            fallbackWorkspaceJid: "web:ws-active",
            fallbackSessionId: "session-active"
        ) == nil)
    }

    @Test("Downloading a send_file attachment targets its own agentId even after switching sessions")
    func downloadUsesAttachmentAgentId() async throws {
        let store = makeStore()
        let attachment = MessageAttachment(
            type: "file",
            data: "",
            mimeType: "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
            name: "design.docx",
            path: "docs/design.docx",
            size: 12,
            agentId: "wt-original"
        )
        let target = try #require(WorkspaceReviewTarget.forFileAttachment(
            attachment,
            chatJid: "web:ws-doc#agent:session-other",
            generation: store.loginGeneration,
            fallbackWorkspaceJid: store.selectedWorkspaceJid,
            fallbackSessionId: store.selectedSessionId
        ))

        // Switch away to a completely different workspace/session before downloading.
        store.selectedWorkspaceJid = "web:ws-switched"
        store.selectedSessionId = "session-switched"

        let captured = CapturedRequests()
        transport.statusBodyHandler = { req in
            captured.append(req)
            return (200, "DOCX-PAYLOAD")
        }

        let localURL = try #require(await store.downloadReviewFile(target))
        defer { try? FileManager.default.removeItem(at: localURL.deletingLastPathComponent()) }

        #expect(try String(contentsOf: localURL, encoding: .utf8) == "DOCX-PAYLOAD")
        #expect(localURL.lastPathComponent == "design.docx")
        let reqURL = try #require(captured.all.last?.url)
        let components = try #require(URLComponents(url: reqURL, resolvingAgainstBaseURL: false))
        #expect(components.percentEncodedPath.contains("/api/groups/web%3Aws-doc/files/download/"))
        #expect(components.queryItems?.first(where: { $0.name == "agentId" })?.value == "wt-original")
    }

    @Test("Account switch mid-download discards stale attachment result")
    func accountSwitchDiscardsStaleAttachmentDownload() async throws {
        let store = makeStore()
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        let attachment = MessageAttachment(
            type: "file",
            data: "",
            mimeType: "application/pdf",
            name: "secret.pdf",
            path: "out/secret.pdf",
            size: 10,
            agentId: "wt-1"
        )
        let target = try #require(WorkspaceReviewTarget.forFileAttachment(
            attachment,
            chatJid: "web:ws-1#agent:wt-1",
            generation: store.loginGeneration,
            fallbackWorkspaceJid: store.selectedWorkspaceJid,
            fallbackSessionId: store.selectedSessionId
        ))
        transport.statusBodyHandler = { _ in
            started.continuation.yield(())
            for await _ in release.stream { break }
            return (200, "STALE-DATA")
        }

        let task = Task { await store.downloadReviewFile(target) }
        for await _ in started.stream { break }
        store.enterDemoMode()
        release.continuation.yield(())
        let downloaded = await task.value
        #expect(downloaded == nil)
        #expect(store.domainErrors.isEmpty)
    }

    @Test("Structured text preview loads CSV/JSON via content endpoint and TSV via UTF-8 download")
    func readReviewTextSupportsCSVTSVAndJSON() async throws {
        let store = makeStore()
        let captured = CapturedRequests()
        transport.statusBodyHandler = { req in
            captured.append(req)
            if req.url?.path.contains("/files/content/") == true {
                return (200, #"{"content":"{\"k\":1}","size":7}"#)
            }
            return (200, "colA\tcolB\n1\t2")
        }

        let jsonTarget = try #require(store.reviewTarget(path: "config.json"))
        let jsonText = try #require(await store.readReviewText(jsonTarget))
        let formatted = WorkspaceFilePreviewLogic.formatJSON(jsonText)
        #expect(formatted.isValid == true)
        #expect(formatted.prettyText.contains("\"k\" : 1"))

        let tsvTarget = try #require(store.reviewTarget(path: "metrics.tsv"))
        let tsvText = try #require(await store.readReviewText(tsvTarget))
        let parsed = WorkspaceFilePreviewLogic.parseTabular(
            tsvText,
            delimiter: WorkspaceFilePreviewLogic.csvDelimiter(for: tsvTarget.path)
        )
        #expect(parsed.headers == ["colA", "colB"])
        #expect(parsed.rows == [["1", "2"]])
        #expect(captured.all.contains { $0.url?.path.contains("/files/download/") == true })
    }

    @Test("Failed file download records user-facing error and does not crash")
    func downloadFailureRecordsFriendlyError() async throws {
        let store = makeStore()
        let target = try #require(store.reviewTarget(path: "missing.xlsx"))
        transport.statusBodyHandler = { _ in
            (404, #"{"error":"File not found"}"#)
        }

        let result = await store.downloadReviewFile(target)
        #expect(result == nil)
        #expect(store.domainErrors[target.id]?.contains("文件已被移动或删除") == true)
    }

    @Test("HCExportableFile resolves sensible filename fallbacks")
    func exportableFileFilename() {
        let url = URL(fileURLWithPath: "/tmp/HappyClawShare/report.xlsx")
        #expect(HCExportableFile(url: url).filename == "report.xlsx")
        #expect(HCExportableFile(url: url, filename: "custom.xlsx").filename == "custom.xlsx")
        #expect(HCExportableFile(url: url, filename: "   ").filename == "report.xlsx")
    }

    @Test("SceneSession reviewTarget prioritizes explicit agentId and attachment metadata")
    func sceneSessionReviewTargetPrioritizesAgentId() throws {
        let defaults = TestDefaults.suite(named: "file-att-scene-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("file-att-scene-\(UUID())")
        defer { try? FileManager.default.removeItem(at: cacheDir) }

        let env = AppEnvironment(
            keychain: FileAttachmentCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let scene = env.makeSceneSession(isMainWindow: true)
        scene.selectedWorkspaceJid = "web:ws-scene"
        scene.selectedSessionId = "session-scene"

        let explicit = try #require(scene.reviewTarget(path: "a.csv", agentId: "wt-explicit"))
        #expect(explicit.workspaceJid == "web:ws-scene")
        #expect(explicit.sessionId == "wt-explicit")
        #expect(explicit.path == "a.csv")

        let attachment = MessageAttachment(
            type: "file",
            data: "",
            mimeType: "application/json",
            name: "state.json",
            path: "out/state.json",
            size: 64,
            agentId: "wt-att"
        )
        let fromAtt = try #require(scene.reviewTarget(for: attachment, chatJid: "web:ws-msg#agent:session-msg"))
        #expect(fromAtt.workspaceJid == "web:ws-msg")
        #expect(fromAtt.sessionId == "wt-att")
        #expect(fromAtt.path == "out/state.json")
    }

    @Test("DemoHub download route allows csv and json text files")
    func demoHubAllowsCSVAndJSONDownloads() async throws {
        let hub = DemoHub()
        let encodedCSV = HappyClawAPIClient.encodedFilePath("data.csv")
        let encodedJSON = HappyClawAPIClient.encodedFilePath("config.json")
        let csvReq = URLRequest(url: URL(string: "https://demo.invalid/api/groups/web%3Ademo/files/download/\(encodedCSV)")!)
        let jsonReq = URLRequest(url: URL(string: "https://demo.invalid/api/groups/web%3Ademo/files/download/\(encodedJSON)")!)

        let (_, csvResp) = try await hub.send(csvReq)
        let (_, jsonResp) = try await hub.send(jsonReq)
        #expect(csvResp.statusCode == 200)
        #expect(jsonResp.statusCode == 200)
    }
}
