import Foundation
import HappyClawChatUI
import HappyClawDesignSystem
import HappyClawSession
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

        // Same workspace without #agent: inherits the active window's fallbackSessionId.
        let sameWorkspaceFallback = try #require(WorkspaceReviewTarget.forFileAttachment(
            noAgent,
            chatJid: "web:ws-active",
            generation: generation,
            fallbackWorkspaceJid: "web:ws-active",
            fallbackSessionId: "session-active"
        ))
        #expect(sameWorkspaceFallback.workspaceJid == "web:ws-active")
        #expect(sameWorkspaceFallback.sessionId == "session-active")

        // Cross-workspace message without #agent: must NOT borrow another workspace's session ID.
        let crossWorkspaceNoAgent = try #require(WorkspaceReviewTarget.forFileAttachment(
            noAgent,
            chatJid: "web:ws-other",
            generation: generation,
            fallbackWorkspaceJid: "web:ws-active",
            fallbackSessionId: "session-active"
        ))
        #expect(crossWorkspaceNoAgent.workspaceJid == "web:ws-other")
        #expect(crossWorkspaceNoAgent.sessionId == nil)

        // Non-file attachments and traversal paths return nil.
        let imageAtt = MessageAttachment(type: "image", data: "AAAA", mimeType: "image/png", name: "a.png")
        let contextAtt = MessageAttachment(type: "automation_run_context", data: "", mimeType: nil, name: nil)
        let traversal = MessageAttachment(type: "file", data: "", mimeType: nil, name: "bad", path: "../../etc/passwd")
        for rejected in [imageAtt, contextAtt, traversal] {
            #expect(WorkspaceReviewTarget.forFileAttachment(
                rejected,
                chatJid: "web:ws-msg#agent:s",
                generation: generation,
                fallbackWorkspaceJid: "web:ws-active",
                fallbackSessionId: "session-active"
            ) == nil)
        }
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

        // Standalone .mmd / .mermaid files load via UTF-8 /files/download/ (not /files/content/).
        let mermaidCaptured = CapturedRequests()
        transport.statusBodyHandler = { req in
            mermaidCaptured.append(req)
            if req.url?.path.contains("/files/content/") == true {
                return (400, #"{"error":"File type not supported for content reading"}"#)
            }
            return (200, "flowchart LR\n  A --> B")
        }
        let mmdTarget = try #require(store.reviewTarget(path: "diagrams/arch.mmd"))
        let mmdText = try #require(await store.readReviewText(mmdTarget))
        #expect(mmdText == "flowchart LR\n  A --> B")
        let mermaidTarget = try #require(store.reviewTarget(path: "diagrams/flow.mermaid"))
        let mermaidText = try #require(await store.readReviewText(mermaidTarget))
        #expect(mermaidText == "flowchart LR\n  A --> B")
        let mermaidPaths = mermaidCaptured.all.compactMap { $0.url?.path }
        #expect(mermaidPaths.count == 2)
        #expect(mermaidPaths.allSatisfy { $0.contains("/files/download/") })
        #expect(!mermaidPaths.contains { $0.contains("/files/content/") })
    }

    @Test("Failed file download (404/401/500) records user-facing error and recovers on retry")
    func downloadFailureRecordsFriendlyError() async throws {
        let store = makeStore()
        let target = try #require(store.reviewTarget(path: "missing.xlsx"))

        transport.statusBodyHandler = { _ in (404, #"{"error":"File not found"}"#) }
        #expect(await store.downloadReviewFile(target) == nil)
        #expect(store.domainErrors[target.id]?.contains("文件已被移动或删除") == true)

        transport.statusBodyHandler = { _ in (500, #"{"error":"Internal Server Error"}"#) }
        #expect(await store.downloadReviewFile(target) == nil)
        #expect(store.domainErrors[target.id]?.contains("服务器出错") == true)

        transport.statusBodyHandler = { _ in (401, #"{"error":"Unauthorized"}"#) }
        #expect(await store.downloadReviewFile(target) == nil)
        #expect(store.domainErrors[target.id]?.contains("登录已失效") == true)

        // Successful retry clears prior domain error.
        transport.statusBodyHandler = { _ in (200, "RECOVERED") }
        let recovered = try #require(await store.downloadReviewFile(target))
        defer { try? FileManager.default.removeItem(at: recovered.deletingLastPathComponent()) }
        #expect(store.domainErrors[target.id] == nil)
        #expect(try String(contentsOf: recovered, encoding: .utf8) == "RECOVERED")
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

    @Test("Opaque path without extension preserves attachment.name for classification, title, and disk download")
    func opaquePathPreservesDisplayNameAndExtension() async throws {
        let store = makeStore()
        let attachment = MessageAttachment(
            type: "file",
            data: "",
            mimeType: "application/pdf",
            name: "Q4 Report.pdf",
            path: "blobs/tmp_12345",
            size: 16,
            agentId: "wt-blob"
        )
        let target = try #require(WorkspaceReviewTarget.forFileAttachment(
            attachment,
            chatJid: "web:ws-1#agent:s1",
            generation: store.loginGeneration,
            fallbackWorkspaceJid: store.selectedWorkspaceJid,
            fallbackSessionId: store.selectedSessionId
        ))
        #expect(target.title == "Q4 Report.pdf")
        #expect(target.downloadFileName == "Q4 Report.pdf")
        #expect(WorkspaceFileKind.classify(target.classificationPath) == .pdf)

        transport.statusBodyHandler = { _ in (200, "%PDF-1.4") }
        let downloaded = try #require(await store.downloadReviewFile(target))
        defer { try? FileManager.default.removeItem(at: downloaded.deletingLastPathComponent()) }
        #expect(downloaded.lastPathComponent == "Q4 Report.pdf")

        // Numeric extension path ("v1.2") defers to recognizable displayName ("report.pdf").
        let numericTarget = WorkspaceReviewTarget(
            generation: store.loginGeneration,
            workspaceJid: "web:ws-1",
            sessionId: "s1",
            path: "blobs/v1.2",
            displayName: "report.pdf"
        )
        #expect(WorkspaceFileKind.classify(numericTarget.classificationPath) == .pdf)

        // Unsafe displayName values ("/", ".", "..", directory prefix) fall back safely.
        for unsafe in ["/", "///", ".", ".."] {
            let safeTarget = WorkspaceReviewTarget(
                generation: store.loginGeneration,
                workspaceJid: "web:ws-1",
                sessionId: "s1",
                path: "blobs/tmp_12345",
                displayName: unsafe
            )
            #expect(safeTarget.downloadFileName == "tmp_12345")
        }
        let prefixed = WorkspaceReviewTarget(
            generation: store.loginGeneration,
            workspaceJid: "web:ws-1",
            sessionId: "s1",
            path: "blobs/tmp_12345",
            displayName: "sub/dir/final.xlsx"
        )
        #expect(prefixed.downloadFileName == "final.xlsx")
    }

    @Test("ChatFileAttachmentCoordinator deduplicates downloads, guards session/modal/busy races, and expires cache")
    func coordinatorStateMachineAndRaces() async throws {
        let coordinator = ChatFileAttachmentCoordinator()
        let targetA = WorkspaceReviewTarget(generation: UUID(), workspaceJid: "web:w", sessionId: "s1", path: "a.docx", displayName: "Deck.docx")
        let targetB = WorkspaceReviewTarget(generation: targetA.generation, workspaceJid: "web:w", sessionId: "s1", path: "b.zip", displayName: "Archive.zip")

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("coord-test-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileA = tempDir.appendingPathComponent("Deck.docx")
        let fileB = tempDir.appendingPathComponent("Archive.zip")
        try Data("A".utf8).write(to: fileA)
        try Data("B".utf8).write(to: fileB)

        var currentTime = Date(timeIntervalSince1970: 1_000)
        var currentSession: String? = "web:w#agent:s1"
        var hasOverlay = false
        var transitionBusy = false
        var shareResult: HCSystemFileShare.PresentationResult = .unavailable
        var downloadCalls = 0
        var toasts: [String] = []
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        var shouldGateDownload = true

        coordinator.cacheTTL = 30
        coordinator.hooks = ChatFileAttachmentCoordinator.Hooks(
            download: { target in
                downloadCalls += 1
                if shouldGateDownload {
                    started.continuation.yield(())
                    for await _ in release.stream { break }
                }
                return target.path == "a.docx" ? fileA : fileB
            },
            isTargetCurrent: { _ in true },
            errorMessage: { _ in "自定义下载失败" },
            showToast: { toasts.append($0) },
            currentSessionKey: { currentSession },
            hasBlockingOverlay: { hasOverlay },
            isTransitionBusy: { transitionBusy },
            presentNativeShare: { _ in shareResult },
            now: { currentTime },
            sleepStep: { await Task.yield() }
        )

        // 1. Concurrent requests deduplicate into a single download; loading state clears on finish.
        let t1 = coordinator.requestFile(target: targetA, mode: .quickLook)
        for await _ in started.stream { break }
        #expect(coordinator.isDownloading(targetA.id) == true)
        let t2 = coordinator.requestFile(target: targetA, mode: .quickLook)
        #expect(downloadCalls == 1)
        release.continuation.yield(())
        await t1?.value
        await t2?.value
        await Task.yield()
        #expect(coordinator.isDownloading(targetA.id) == false)
        #expect(coordinator.isDownloaded(targetA.id) == true)
        #expect(coordinator.quickLookURL == fileA)

        // 2. Cache hit within TTL avoids re-download; switching session suppresses presentation.
        shouldGateDownload = false
        coordinator.quickLookURL = nil
        currentSession = "web:w#agent:s1"
        transitionBusy = true
        let switchedTask = coordinator.requestFile(target: targetA, mode: .quickLook)
        currentSession = "web:w#agent:s2"
        transitionBusy = false
        await switchedTask?.value
        #expect(downloadCalls == 1)
        #expect(coordinator.quickLookURL == nil)

        // 3. busyTransitioning never falls back to .fileExporter and notifies user.
        currentSession = "web:w#agent:s1"
        shareResult = .busyTransitioning
        let busyTask = coordinator.requestFile(target: targetB, mode: .export(suggestedFilename: "Archive.zip"))
        await busyTask?.value
        await Task.yield()
        #expect(coordinator.isExportingFile == false)
        #expect(toasts.last?.contains("切换") == true)

        // 4. unavailable falls back to .fileExporter with suggestedFilename.
        shareResult = .unavailable
        let exportTask = coordinator.requestFile(target: targetB, mode: .export(suggestedFilename: "Archive.zip"))
        await exportTask?.value
        await Task.yield()
        #expect(coordinator.isExportingFile == true)
        #expect(coordinator.exportFile?.filename == "Archive.zip")

        // 5. Blocking overlay suppresses presenting another file on top.
        coordinator.isExportingFile = false
        hasOverlay = true
        let blockedTask = coordinator.requestFile(target: targetA, mode: .quickLook)
        await blockedTask?.value
        #expect(coordinator.quickLookURL == nil)
        hasOverlay = false

        // 6. TTL expiry and explicit invalidate force a fresh download.
        let callsBeforeExpire = downloadCalls
        currentTime = currentTime.addingTimeInterval(31)
        let expiredTask = coordinator.requestFile(target: targetA, mode: .quickLook)
        await expiredTask?.value
        await Task.yield()
        #expect(downloadCalls == callsBeforeExpire + 1)

        coordinator.quickLookURL = nil
        coordinator.invalidate(targetID: targetA.id)
        #expect(coordinator.isDownloaded(targetA.id) == false)

        // 7. User cancellation in fileExporter does not toast an error; real error does.
        let toastCountBefore = toasts.count
        coordinator.handleExportCompletion(.failure(CancellationError()))
        coordinator.handleExportCompletion(.failure(NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError)))
        #expect(toasts.count == toastCountBefore)
        coordinator.handleExportCompletion(.failure(NSError(domain: NSCocoaErrorDomain, code: NSFileWriteNoPermissionError)))
        #expect(toasts.count == toastCountBefore + 1)

        // 8. QuickLook switching from file A to file B, same-file re-trigger, and export while QuickLook is open.
        coordinator.quickLookURL = fileA
        let switchToB = coordinator.requestFile(target: targetB, mode: .quickLook)
        await switchToB?.value
        await Task.yield()
        #expect(coordinator.quickLookURL == fileB)

        let retriggerB = coordinator.requestFile(target: targetB, mode: .quickLook)
        await retriggerB?.value
        await Task.yield()
        #expect(coordinator.quickLookURL == fileB)

        shareResult = .unavailable
        let exportWhileQuickLook = coordinator.requestFile(target: targetA, mode: .export(suggestedFilename: "Deck.docx"))
        await exportWhileQuickLook?.value
        await Task.yield()
        #expect(coordinator.quickLookURL == nil)
        #expect(coordinator.isExportingFile == true)
        coordinator.isExportingFile = false
    }

    @Test("Attachment-ref review targets reject workspace delete and text save mutations without HTTP calls")
    func attachmentRefTargetsRejectWorkspaceMutations() async throws {
        let store = makeStore()
        let captured = CapturedRequests()
        transport.statusBodyHandler = { req in
            captured.append(req)
            return (200, "{}")
        }
        let attachment = MessageAttachment(
            type: "file",
            data: "",
            mimeType: "text/plain",
            name: "notes.txt",
            ref: "abcdef0123456789.txt"
        )
        let target = try #require(WorkspaceReviewTarget.forFileAttachment(
            attachment,
            chatJid: "web:ws-1#agent:s1",
            generation: store.loginGeneration,
            fallbackWorkspaceJid: store.selectedWorkspaceJid,
            fallbackSessionId: store.selectedSessionId
        ))
        #expect(target.attachmentRef == "abcdef0123456789.txt")
        let workspacePathTarget = WorkspaceReviewTarget(
            generation: store.loginGeneration,
            workspaceJid: "web:ws-1",
            sessionId: "s1",
            path: "abcdef0123456789.txt"
        )
        #expect(target.id != workspacePathTarget.id)
        #expect(await store.deleteReviewFile(target) == false)
        #expect(await store.saveReviewText(target, original: "a", draft: "b") == false)
        #expect(captured.all.isEmpty)

        // Unavailable ref-only image export fails explicitly instead of producing an empty 0-byte file.
        let emptyExport = HCShareableImageTransfer(base64: "", mimeType: "image/png", loadOriginal: { nil })
        await #expect(throws: HCShareableImageTransfer.ExportError.self) {
            _ = try await emptyExport.exportDataOrThrow()
        }

        // Initial userEpoch 0 -> 1 transition invalidates review targets created before user-ID recreation.
        let epoch0Target = try #require(store.reviewTarget(path: "secret.txt"))
        #expect(epoch0Target.userEpoch == 0)
        #expect(store.reviewIsCurrent(epoch0Target) == true)
        store.sharedData.messageCacheUserEpoch = 1
        #expect(store.reviewIsCurrent(epoch0Target) == false)
    }

    @Test("ChatFileAttachmentCoordinator handles download failure, mode upgrade in flight, and resetAll race safely")
    func coordinatorFailureModeUpgradeAndResetRace() async throws {
        let coordinator = ChatFileAttachmentCoordinator()
        let target = WorkspaceReviewTarget(generation: UUID(), workspaceJid: "web:w", sessionId: "s1", path: "doc.docx")
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("coord-race-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let localFile = tempDir.appendingPathComponent("doc.docx")
        try Data("OK".utf8).write(to: localFile)

        @MainActor final class RaceState {
            var currentSession: String? = "web:w#agent:s1"
            var toasts: [String] = []
            var failDownload = true
            var gate: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)?
            var started: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)?
        }
        let state = RaceState()

        coordinator.hooks = ChatFileAttachmentCoordinator.Hooks(
            download: { _ in
                if let s = state.started { s.continuation.yield(()) }
                if let g = state.gate {
                    for await _ in g.stream { break }
                }
                return state.failDownload ? nil : localFile
            },
            isTargetCurrent: { _ in true },
            errorMessage: { _ in "网络超时" },
            showToast: { state.toasts.append($0) },
            currentSessionKey: { state.currentSession },
            hasBlockingOverlay: { false },
            isTransitionBusy: { false },
            presentNativeShare: { _ in .unavailable },
            sleepStep: { await Task.yield() }
        )

        // 1. Download failure clears downloading state and shows toast when visible in same session.
        let failTask = coordinator.requestFile(target: target, mode: .quickLook)
        await failTask?.value
        #expect(coordinator.isDownloading(target.id) == false)
        #expect(state.toasts == ["网络超时"])

        // 2. Failure after switching away from origin session does not toast into the new session.
        let sGate = AsyncStream.makeStream(of: Void.self)
        let rGate = AsyncStream.makeStream(of: Void.self)
        state.started = sGate
        state.gate = rGate
        let bgFailTask = coordinator.requestFile(target: target, mode: .quickLook)
        for await _ in sGate.stream { break }
        state.currentSession = "web:w#agent:s2"
        rGate.continuation.yield(())
        await bgFailTask?.value
        #expect(state.toasts.count == 1)

        // 3. In-flight mode upgrade (.export -> .quickLook) honors latest mode on completion.
        state.currentSession = "web:w#agent:s1"
        state.failDownload = false
        let sGate2 = AsyncStream.makeStream(of: Void.self)
        let rGate2 = AsyncStream.makeStream(of: Void.self)
        state.started = sGate2
        state.gate = rGate2
        let first = coordinator.requestFile(target: target, mode: .export(suggestedFilename: "doc.docx"))
        for await _ in sGate2.stream { break }
        let second = coordinator.requestFile(target: target, mode: .quickLook)
        rGate2.continuation.yield(())
        await first?.value
        await second?.value
        await Task.yield()
        #expect(coordinator.isExportingFile == false)
        #expect(coordinator.quickLookURL == localFile)

        // 4. resetAll() cancels old download; finishing old download cannot clear a newer download's token.
        coordinator.invalidate(targetID: target.id)
        coordinator.quickLookURL = nil
        let oldStart = AsyncStream.makeStream(of: Void.self)
        let oldRelease = AsyncStream.makeStream(of: Void.self)
        state.started = oldStart
        state.gate = oldRelease
        let oldTask = coordinator.requestFile(target: target, mode: .quickLook)
        for await _ in oldStart.stream { break }

        coordinator.resetAll()
        let newStart = AsyncStream.makeStream(of: Void.self)
        let newRelease = AsyncStream.makeStream(of: Void.self)
        state.started = newStart
        state.gate = newRelease
        let newTask = coordinator.requestFile(target: target, mode: .quickLook)
        for await _ in newStart.stream { break }

        // Release old cancelled task first: it must NOT clear `isDownloading(target.id)` owned by `newTask`.
        oldRelease.continuation.yield(())
        await oldTask?.value
        #expect(coordinator.isDownloading(target.id) == true)

        newRelease.continuation.yield(())
        await newTask?.value
        await Task.yield()
        #expect(coordinator.isDownloading(target.id) == false)
        #expect(coordinator.quickLookURL == localFile)

        // 5. Slow file A finishing after faster file B caches A without hijacking B's QuickLook.
        let targetSlow = WorkspaceReviewTarget(generation: target.generation, workspaceJid: "web:w", sessionId: "s1", path: "slow.docx")
        let targetFast = WorkspaceReviewTarget(generation: target.generation, workspaceJid: "web:w", sessionId: "s1", path: "fast.docx")
        let slowFile = tempDir.appendingPathComponent("slow.docx")
        let fastFile = tempDir.appendingPathComponent("fast.docx")
        try Data("SLOW".utf8).write(to: slowFile)
        try Data("FAST".utf8).write(to: fastFile)

        let slowStart = AsyncStream.makeStream(of: Void.self)
        let slowRelease = AsyncStream.makeStream(of: Void.self)
        coordinator.quickLookURL = nil
        coordinator.hooks.download = { req in
            if req.path == "slow.docx" {
                slowStart.continuation.yield(())
                for await _ in slowRelease.stream { break }
                return slowFile
            }
            return fastFile
        }
        let slowTask = coordinator.requestFile(target: targetSlow, mode: .quickLook)
        for await _ in slowStart.stream { break }
        let fastTask = coordinator.requestFile(target: targetFast, mode: .quickLook)
        await fastTask?.value
        await Task.yield()
        #expect(coordinator.quickLookURL == fastFile)

        slowRelease.continuation.yield(())
        await slowTask?.value
        await Task.yield()
        #expect(coordinator.isDownloaded(targetSlow.id) == true)
        #expect(coordinator.quickLookURL == fastFile)

        // 6. Failure after handleDisappear() suppresses toast.
        let hiddenTarget = WorkspaceReviewTarget(generation: target.generation, workspaceJid: "web:w", sessionId: "s1", path: "gone.pdf")
        let hideStart = AsyncStream.makeStream(of: Void.self)
        let hideRelease = AsyncStream.makeStream(of: Void.self)
        coordinator.hooks.download = { _ in
            hideStart.continuation.yield(())
            for await _ in hideRelease.stream { break }
            return nil
        }
        let toastsBeforeHide = state.toasts.count
        let hiddenTask = coordinator.requestFile(target: hiddenTarget, mode: .quickLook)
        for await _ in hideStart.stream { break }
        coordinator.handleDisappear()
        hideRelease.continuation.yield(())
        await hiddenTask?.value
        #expect(state.toasts.count == toastsBeforeHide)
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

    @Test("Account teardown purges WorkspaceChunkHighlightCache to prevent cross-account memory leakage")
    func accountTeardownPurgesWorkspaceChunkHighlightCache() async {
        let store = makeStore()
        let palette = HappyClawPalette(scheme: .orange, isDark: false, useAnthropicSerif: false)
        let sample = "let secretToken = \"account-a-only-\(UUID().uuidString)\""

        _ = WorkspaceChunkHighlightCache.shared.highlighted(text: sample, language: "swift", palette: palette)
        #expect(WorkspaceChunkHighlightCache.shared.contains(text: sample, language: "swift", palette: palette))

        _ = store.prepareForSessionClose(reason: .signOut())
        #expect(!WorkspaceChunkHighlightCache.shared.contains(text: sample, language: "swift", palette: palette))
    }
}
