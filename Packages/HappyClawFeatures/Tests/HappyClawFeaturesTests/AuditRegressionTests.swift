import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

private final class AuditCredentials: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var credentials: ServerCredentials?
    func save(_ credentials: ServerCredentials) throws { lock.withLock { self.credentials = credentials } }
    func load() -> ServerCredentials? { lock.withLock { credentials } }
    func clear() { lock.withLock { credentials = nil } }
}

private final class AuditURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) async -> (Int, String))?
    private var loadingTask: Task<Void, Never>?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        loadingTask = Task {
            let (status, body) = await Self.handler?(request) ?? (200, "{}")
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { loadingTask?.cancel() }
}

private actor AuditRequests {
    var paths: [String] = []
    var authorizations: [String?] = []
    func record(_ request: URLRequest) {
        paths.append(request.url!.path)
        authorizations.append(request.value(forHTTPHeaderField: "Authorization"))
    }
}

@Suite("Audit AppStore regressions", .serialized)
@MainActor
struct AuditRegressionTests {
    private func makeStore(cloudStore: InMemoryKeyValueCloudStore = InMemoryKeyValueCloudStore(), defaults: UserDefaults? = nil, cloudEnabled: Bool = true) -> AppStore {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AuditURLProtocol.self]
        let defaults = defaults ?? UserDefaults(suiteName: "hc-audit-\(UUID())")!
        defaults.set(cloudEnabled, forKey: AppStore.iCloudSyncEnabledKey)
        let store = AppStore(keychain: AuditCredentials(), userDefaults: defaults,
                             cloudStore: cloudStore, urlSession: URLSession(configuration: config),
                             stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("hc-audit-\(UUID())"),
                             autoRestore: false, enableWebSocket: false)
        connect(store)
        return store
    }

    private func connect(_ store: AppStore, server: String = "https://a.example.com", username: String = "alice") {
        store.serverURLString = server
        store.activateIdentity(serverURL: server, username: username)
        store.currentUser = UserPublic(id: username, username: username)
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: server)!, sessionToken: "old-token", session: store.urlSession)
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:same"
        store.selectedSessionId = "same"
    }

    @Test("Server, user and login generations isolate drafts, cache and transient state")
    func identityIsolation() async {
        let store = makeStore()
        defer { AuditURLProtocol.handler = nil }
        let key = store.activeSessionKey!
        let originalNamespace = store.identityNamespace
        let originalGeneration = store.loginGeneration
        let cache = store.stateCacheDirectory
        store.composerText = "secret"
        store.followUpsBySessionKey[key] = []
        store.activeRunIdBySessionKey[key] = "run"
        store.turnTraceFailedKeys.insert("trace")
        store.addComposerAttachment(OutgoingImageAttachment(data: "aGVsbG8=", mimeType: "image/png"))
        await store.signOut()
        #expect(!store.isCurrentGeneration(originalGeneration))
        #expect(store.followUpsBySessionKey.isEmpty && store.activeRunIdBySessionKey.isEmpty)
        #expect(store.turnTraceFailedKeys.isEmpty && store.composerAttachments.isEmpty)
        #expect(store.draftsBySessionKey["\(originalNamespace)::\(key)"]?.text == "secret")
        #expect(store.composerText.isEmpty)
        connect(store, server: "https://b.example.com")
        #expect(store.identityNamespace != originalNamespace)
        #expect(store.stateCacheDirectory != cache)
        #expect(store.draftText(for: "web:same", sessionId: "same") == nil)
        connect(store, username: "bob")
        #expect(store.identityNamespace != originalNamespace)
        #expect(store.draftText(for: "web:same", sessionId: "same") == nil)
    }

    @Test("Late workspace response cannot repopulate a switched account or disk cache")
    func lateWorkspaceResponse() async {
        let store = makeStore()
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        AuditURLProtocol.handler = { request in
            if request.url!.path == "/api/groups" {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (200, #"{"groups":[{"jid":"web:old","name":"old","folder":"old"}],"sessions_by_group":{}}"#)
            }
            return (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        let refresh = Task { await store.refreshWorkspaces() }
        for await _ in started.stream { break }
        await store.signOut()
        connect(store, server: "https://b.example.com")
        released.continuation.yield(())
        await refresh.value
        #expect(store.workspaces.isEmpty)
        let cached: [WorkspaceGroup]? = HCStateCache.load("workspaces", in: store.stateCacheDirectory)
        #expect(cached == nil)
    }

    @Test("Repeated started acknowledgements retain buffered text and completed runs stay finished")
    func repeatedRunStart() {
        let store = makeStore()
        let key = store.activeSessionKey!
        store.startRun(chatJid: key, runId: "run")
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "hello")))
        store.startRun(chatJid: key, runId: "run")
        store.flushAllPendingStreamDeltas()
        #expect(store.activeReducer.partialText == "hello")
        store.handleSocketEvent(.runFinished(chatJid: key, runId: "run"))
        store.startRun(chatJid: key, runId: "run")
        #expect(!store.activeReducer.isStreaming)
        store.startRun(chatJid: key, runId: "new-run")
        #expect(store.activeReducer.partialText.isEmpty)
        #expect(store.activeReducer.isStreaming)
        store.startRun(chatJid: key, runId: "run")
        #expect(store.activeRunId == "new-run")
    }

    @Test("Streaming content before REST started survives WS starts with or without a run ID", arguments: [true, false])
    func websocketBeforeSendResponse(knownRunId: Bool) async {
        let store = makeStore()
        let key = store.activeSessionKey!
        AuditURLProtocol.handler = { request in
            if request.url!.path == "/api/messages", request.httpMethod == "POST" {
                await store.handleSocketEvent(.runStarted(chatJid: key, runId: knownRunId ? "early-run" : nil))
                await store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "early text")))
                await store.flushAllPendingStreamDeltas()
                return (200, #"{"success":true,"disposition":"started","runId":"early-run","messageId":"sent"}"#)
            }
            return (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        store.composerText = "hello"
        await store.sendCurrentDraft()
        store.flushAllPendingStreamDeltas()
        #expect(store.activeReducer.partialText == "early text")
    }

    @Test("A direct request that survives logout cannot write its result or its error")
    func lateSessionResponse() async {
        let store = makeStore()
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        AuditURLProtocol.handler = { request in
            if request.url!.path.hasSuffix("/agents") {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (200, #"{"agents":[{"id":"old","name":"old"}]}"#)
            }
            return (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        let refresh = Task { await store.refreshSessions(workspaceJid: "web:same") }
        for await _ in started.stream { break }
        await store.signOut()
        connect(store, server: "https://b.example.com")
        released.continuation.yield(())
        await refresh.value
        #expect(store.sessionsByWorkspace.isEmpty)
        #expect(store.chatError == nil)
    }

    @Test("Attachments and failed sends remain attached to their original conversation")
    func failedSendAfterSwitch() async {
        let store = makeStore()
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        AuditURLProtocol.handler = { request in
            if request.url!.path == "/api/messages", request.httpMethod == "POST" {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (403, #"{"error":"denied"}"#)
            }
            return (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        store.composerText = "draft A"
        store.addComposerAttachment(OutgoingImageAttachment(data: "aGVsbG8=", mimeType: "image/png"))
        let send = Task { await store.sendCurrentDraft() }
        for await _ in started.stream { break }
        await store.selectSession(workspaceJid: "web:same", sessionId: "B")
        #expect(store.composerAttachments.isEmpty)
        store.composerText = "draft B"
        released.continuation.yield(())
        await send.value
        #expect(store.composerText == "draft B")
        #expect(store.composerAttachments.isEmpty)
        await store.selectSession(workspaceJid: "web:same", sessionId: "same")
        #expect(store.composerText == "draft A")
        #expect(store.composerAttachments.count == 1)
    }

    @Test("Late photo loading targets the original session and ignores retired identities")
    func latePhoto() async {
        let store = makeStore()
        let key = store.activeSessionKey!
        let generation = store.loginGeneration
        AuditURLProtocol.handler = { _ in (200, "{}") }
        defer { AuditURLProtocol.handler = nil }
        await store.selectSession(workspaceJid: "web:same", sessionId: "B")
        let attachment = OutgoingImageAttachment(data: "aGVsbG8=", mimeType: "image/png")
        store.addComposerAttachment(attachment, to: key, generation: generation)
        #expect(store.composerAttachments.isEmpty)
        await store.selectSession(workspaceJid: "web:same", sessionId: "same")
        #expect(store.composerAttachments == [attachment])
        await store.signOut()
        store.addComposerAttachment(attachment, to: key, generation: generation)
        #expect(store.composerAttachments.isEmpty && store.attachmentsBySessionKey.isEmpty)
    }

    @Test("A failed capability remains retryable when sibling endpoints succeed")
    func partialCapabilities() async {
        let store = makeStore()
        let requests = AuditRequests()
        AuditURLProtocol.handler = { request in
            await requests.record(request)
            if request.url!.path.contains("plugins") { return (403, #"{"error":"forbidden"}"#) }
            return (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        await store.loadCapabilitiesIfNeeded()
        #expect(store.domainErrors["plugins"]?.hasPrefix("加载插件失败") == true)
        #expect(store.platformToast == nil)
        #expect(!store.refreshCoalescer.isFresh("plugins", ttl: 45))
        #expect(store.refreshCoalescer.isFresh("skills", ttl: 45))
        await store.loadCapabilitiesIfNeeded()
        let paths = await requests.paths
        #expect(paths.filter { $0.contains("plugins") }.count == 2)
    }

    @Test("Signout unregisters APNs using the old client before logout")
    func unregisterPush() async {
        let store = makeStore()
        let requests = AuditRequests()
        AuditURLProtocol.handler = { request in
            await requests.record(request)
            return (200, #"{"success":true}"#)
        }
        defer { AuditURLProtocol.handler = nil }
        await store.syncAPNsTokenToServer("abc123")
        try? store.keychain.save(ServerCredentials(serverURL: store.serverURLString, username: "alice", sessionToken: "old-token"))
        store.apiClient = nil // A transient restore failure may have released the client.
        await store.signOut()
        let paths = await requests.paths
        let unregister = paths.firstIndex(of: "/api/push/apns/unregister")
        let logout = paths.firstIndex(of: "/api/auth/logout")
        #expect(unregister != nil && logout != nil)
        if let unregister, let logout {
            #expect(unregister < logout)
            let authorizations = await requests.authorizations
            #expect(authorizations[unregister] == "Bearer old-token")
        }
    }

    @Test("Message copies preserve workflow snapshots across refresh and trace updates")
    func workflowMerge() {
        let store = makeStore()
        let key = store.activeSessionKey!
        let workflow = WorkflowRunSnapshot(taskId: "task", summary: "workflow")
        let existing = ChatMessage(id: "m", chatJid: key, sender: "assistant", senderName: "HappyClaw", content: "reply", timestamp: "2026-12-06", isFromMe: true, workflowRuns: [workflow])
        let incoming = ChatMessage(id: "m", chatJid: key, sender: "assistant", senderName: "HappyClaw", content: "reply", timestamp: "2026-12-06", isFromMe: true)
        #expect(store.mergeMessage(incoming: incoming, existing: existing).workflowRuns == [workflow])
        store.messagesBySessionKey[key] = [existing]
        store.handleSocketEvent(.messageTrace(chatJid: key, messageId: "m", turnId: "turn"))
        #expect(store.activeMessages.first?.workflowRuns == [workflow])
    }

    @Test("Scheme inference always defaults to HTTPS, including nonstandard ports and IPs")
    func secureServerDefaults() {
        let store = makeStore()
        for host in ["claw.example.com:8443", "203.0.113.1:8080", "192.168.1.1:3000", "localhost:8080", "[::1]:8443"] {
            #expect(store.normalizeServerURL(host) == "https://\(host)")
        }
        #expect(store.normalizeServerURL(" http://localhost:3000/ ") == "http://localhost:3000")
    }
    @Test("Logout preserves own and other identities' persisted drafts with or without iCloud", arguments: [true, false])
    func logoutPreservesDrafts(cloudEnabled: Bool) async throws {
        let cloud = InMemoryKeyValueCloudStore()
        let store = makeStore(cloudStore: cloud, cloudEnabled: cloudEnabled)
        AuditURLProtocol.handler = { _ in (200, "{}") }
        defer { AuditURLProtocol.handler = nil }
        let ownKey = store.draftKey(store.activeSessionKey!)
        let otherKey = AppStore.namespace(serverURL: "https://b.example.com", username: "bob") + "::other"
        store.draftsBySessionKey[otherKey] = SyncedDraft(text: "other identity")
        store.composerText = "keep me"
        store.pushCloudSnapshotIfEnabled()
        let cloudBefore = cloud.data(forKey: CloudSyncEngine.snapshotKey)
        let deletionsBefore = store.draftDeletions
        await store.signOut()
        #expect(store.draftDeletions == deletionsBefore)
        #expect(cloud.data(forKey: CloudSyncEngine.snapshotKey) == cloudBefore)
        let saved = AppStore.loadLocalDrafts(from: store.userDefaults)
        #expect(saved[ownKey]?.text == "keep me")
        #expect(saved[otherKey]?.text == "other identity")
        connect(store)
        #expect(store.draftText(for: "web:same", sessionId: "same") == "keep me")
        if cloudEnabled {
            let secondDevice = makeStore(cloudStore: cloud)
            #expect(secondDevice.draftText(for: "web:same", sessionId: "same") == "keep me")
        }
    }

    @Test("Legacy drafts migrate once at identity activation, preserving newer namespaced data")
    func migrateLegacyDrafts() throws {
        let defaults = UserDefaults(suiteName: "hc-migration-\(UUID())")!
        let namespace = AppStore.namespace(serverURL: "https://a.example.com", username: "alice")
        let legacyKey = SessionAddress.runtimeJid(workspaceJid: "web:same", sessionId: "same")
        let otherKey = AppStore.namespace(serverURL: "https://b.example.com", username: "bob") + "::other"
        let drafts = [legacyKey: SyncedDraft(text: "legacy", updatedAt: 10),
                      namespace + "::collision": SyncedDraft(text: "newer", updatedAt: 20),
                      "collision": SyncedDraft(text: "older", updatedAt: 10),
                      otherKey: SyncedDraft(text: "other", updatedAt: 10)]
        defaults.set(try JSONEncoder().encode(drafts), forKey: AppStore.localDraftsDefaultsKey)
        // A demo visit must not claim pre-upgrade drafts for its synthetic identity.
        let unconnected = AppStore(keychain: AuditCredentials(), userDefaults: defaults,
                                   cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false, enableWebSocket: false)
        unconnected.enterDemoMode()
        #expect(AppStore.loadLocalDrafts(from: defaults)[legacyKey]?.text == "legacy")
        let store = makeStore(defaults: defaults, cloudEnabled: false)
        #expect(store.draftText(for: "web:same", sessionId: "same") == "legacy")
        let saved = AppStore.loadLocalDrafts(from: defaults)
        #expect(saved[legacyKey] == nil && saved["collision"] == nil)
        #expect(saved[namespace + "::collision"]?.text == "newer")
        #expect(saved[otherKey]?.text == "other")
        connect(store, server: "https://b.example.com", username: "bob")
        #expect(store.draftText(for: "web:same", sessionId: "same") == nil)
        #expect(store.draftsBySessionKey == saved)
    }

    @Test("Legacy cloud drafts migrate on import after activation")
    func migrateCloudDrafts() {
        let cloud = InMemoryKeyValueCloudStore()
        let store = makeStore(cloudStore: cloud)
        let key = store.activeSessionKey!
        CloudSyncEngine(store: cloud).saveSnapshot(CloudSyncSnapshot(drafts: [key: SyncedDraft(text: "cloud legacy")]))
        store.syncWithCloudNow(showFeedback: false)
        #expect(store.draftsBySessionKey[key] == nil)
        #expect(store.draftsBySessionKey[store.draftKey(key)]?.text == "cloud legacy")
        #expect(CloudSyncEngine(store: cloud).loadRemoteSnapshot()?.drafts[key] == nil)
    }

    @Test("Run start deduplication keeps only the eight most recent IDs per session")
    func boundedRunIds() {
        let store = makeStore()
        let key = store.activeSessionKey!
        for index in 0..<20 { store.startRun(chatJid: key, runId: "run-\(index)") }
        #expect(store.startedRunIdsBySessionKey[key] == (12..<20).map { "run-\($0)" })
        store.startRun(chatJid: "other", runId: "other-run")
        store.startRun(chatJid: key, runId: "run-19")
        #expect(store.startedRunIdsBySessionKey[key]?.count == 8)
        #expect(store.startedRunIdsBySessionKey["other"] == ["other-run"])
    }

    @Test("Absent optional capabilities do not show errors or toasts", arguments: [404, 405])
    func unsupportedDomains(status: Int) async {
        let store = makeStore()
        store.domainErrors["plugins"] = "stale error"
        AuditURLProtocol.handler = { _ in (status, #"{"error":"unsupported"}"#) }
        defer { AuditURLProtocol.handler = nil }
        await store.refreshPlatformOverview()
        #expect(store.domainErrors.isEmpty)
        #expect(store.platformToast == nil)
        #expect(store.refreshCoalescer.isFresh("plugins", ttl: 45))
    }

    @Test("Batch refresh aggregates real failures into one readable summary")
    func platformFailureSummary() async {
        let store = makeStore()
        AuditURLProtocol.handler = { _ in (500, #"{"error":"unavailable"}"#) }
        defer { AuditURLProtocol.handler = nil }
        await store.refreshPlatformOverview()
        #expect(store.domainErrors.count == 10)
        #expect(store.domainErrors["workItems"]?.hasPrefix("加载工作项失败") == true)
        #expect(store.domainErrors["memory"]?.hasPrefix("加载记忆失败") == true)
        #expect(store.platformToast?.hasPrefix("部分平台数据加载失败：") == true)
        #expect(store.platformToast?.contains("MCP 服务") == true)
        #expect(store.platformToast?.contains("workItems") == false)
    }

    @Test("Initial memory loads share refresh errors, retry failures and cache unsupported endpoints", arguments: [404, 405, 500])
    func initialMemoryErrors(status: Int) async {
        let store = makeStore()
        let requests = AuditRequests()
        AuditURLProtocol.handler = { request in
            await requests.record(request)
            return request.url!.path.hasPrefix("/api/memory/") ? (status, "{}") : (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        await store.loadPlatformOverviewIfNeeded()
        #expect(store.loadedMemoryWorkspaceJid == nil)
        #expect((store.domainErrors["memory"] != nil) == (status == 500))
        await store.loadPlatformOverviewIfNeeded()
        let paths = await requests.paths
        #expect(paths.filter { $0.hasPrefix("/api/memory/") }.count == (status == 500 ? 2 : 1))
        #expect(store.loadedPlatformCounts == [.skills, .mcpServers, .plugins, .channels, .workItems])
        #expect(store.platformToast == nil)
        AuditURLProtocol.handler = { _ in (200, "{}") }
        await store.refreshPlatformOverview()
        #expect(store.domainErrors.isEmpty)
        #expect(store.loadedMemoryWorkspaceJid == store.selectedWorkspaceJid)
    }

    @Test("Late initial memory results cannot write into a new generation or workspace", arguments: [true, false])
    func lateInitialMemory(switchIdentity: Bool) async {
        let store = makeStore()
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        AuditURLProtocol.handler = { request in
            if request.url!.path.hasPrefix("/api/memory/") {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (200, #"{"items":[{"id":"old","kind":"fact","title":"old","content":"old"}]}"#)
            }
            return (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        let load = Task { await store.loadPlatformOverviewIfNeeded() }
        for await _ in started.stream { break }
        if switchIdentity {
            await store.signOut()
            connect(store) // Same workspace JID, different login generation.
        } else {
            store.selectedWorkspaceJid = "web:other"
        }
        released.continuation.yield(())
        await load.value
        #expect(store.memoryItems.isEmpty)
        #expect(store.loadedMemoryWorkspaceJid == nil)
        #expect(store.domainErrors["memory"] == nil)
        #expect(!store.refreshCoalescer.isFresh("memory-web:same", ttl: 30))
    }

    @Test("Late ASR status cannot overwrite the next identity")
    func lateASRStatus() async {
        let store = makeStore()
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        AuditURLProtocol.handler = { request in
            if request.url!.path == "/api/audio/transcribe/status" {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (200, #"{"configured":true,"model":"old-model"}"#)
            }
            return (200, "{}")
        }
        defer { AuditURLProtocol.handler = nil }
        let load = Task { await store.refreshServerAudioTranscribeStatus() }
        for await _ in started.stream { break }
        await store.signOut()
        connect(store)
        released.continuation.yield(())
        await load.value
        #expect(!store.serverAudioTranscribeStatus.configured)
        #expect(store.serverAudioTranscribeStatus.model == nil)
    }

}
