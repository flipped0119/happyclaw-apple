import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawDemo
import HappyClawKit
import Observation
import Testing
@testable import HappyClawFeatures
import HappyClawFeatureSupport

private final class AuditCredentials: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var credentials: ServerCredentials?
    func save(_ credentials: ServerCredentials) throws { lock.withLock { self.credentials = credentials } }
    func load() -> ServerCredentials? { lock.withLock { credentials } }
    func clear() { lock.withLock { credentials = nil } }
}

private actor AuditRequests {
    var paths: [String] = []
    var authorizations: [String?] = []
    func record(_ request: URLRequest) {
        paths.append(request.url!.path)
        authorizations.append(request.value(forHTTPHeaderField: "Authorization"))
    }
}

@Suite("Audit AppStore regressions", .timeLimit(.minutes(1)))
@MainActor
struct AuditRegressionTests {
    private let transport = StubHTTPTransport(handler: { StubHTTPTransport.response(for: $0, status: 200, body: "{}") })

    private func makeStore(cloudStore: InMemoryKeyValueCloudStore = InMemoryKeyValueCloudStore(), defaults: UserDefaults? = nil, cloudEnabled: Bool = true) -> AppStore {
        let defaults = defaults ?? TestDefaults.suite(named: "hc-audit-\(UUID())")!
        defaults.set(cloudEnabled, forKey: AppStore.iCloudSyncEnabledKey)
        let store = AppStore(keychain: AuditCredentials(), userDefaults: defaults,
                             cloudStore: cloudStore, httpTransport: transport,
                             stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("hc-audit-\(UUID())"),
                             autoRestore: false, enableWebSocket: false)
        connect(store)
        return store
    }

    private func connect(_ store: AppStore, server: String = "https://a.example.com", username: String = "alice") {
        store.serverURLString = server
        store.activateIdentity(serverURL: server, username: username)
        store.reconcileAuthenticatedAccountUser(UserPublic(id: username, username: username))
        store.apiClient = store.makeAPIClient(baseURL: URL(string: server)!, sessionToken: "old-token")
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:same"
        store.selectedSessionId = "same"
    }

    @Test("Server, user and login generations isolate drafts, cache and transient state")
    func identityIsolation() async {
        let store = makeStore()
        let key = store.activeSessionKey!
        let originalNamespace = store.identityNamespace
        let originalGeneration = store.loginGeneration
        let originalScope = store.taskScope
        let cache = store.stateCacheDirectory
        store.composerText = "secret"
        store.followUpsBySessionKey[key] = []
        store.activeRunIdBySessionKey[key] = "run"
        store.turnTraceFailedKeys.insert("trace")
        store.addComposerAttachment(OutgoingImageAttachment(data: "aGVsbG8=", mimeType: "image/png"))
        await store.signOut()
        #expect(originalScope.isClosed && store.loginGeneration != originalGeneration)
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
        transport.statusBodyHandler = { request in
            if request.url!.path == "/api/groups" {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (200, #"{"groups":[{"jid":"web:old","name":"old","folder":"old"}],"sessions_by_group":{}}"#)
            }
            return (200, "{}")
        }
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
        transport.statusBodyHandler = { request in
            if request.url!.path == "/api/messages", request.httpMethod == "POST" {
                await store.handleSocketEventCommitted(.runStarted(chatJid: key, runId: knownRunId ? "early-run" : nil))
                await store.handleSocketEventCommitted(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "early text")))
                await store.flushAllPendingStreamDeltas()
                return (200, #"{"success":true,"disposition":"started","runId":"early-run","messageId":"sent"}"#)
            }
            return (200, "{}")
        }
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
        transport.statusBodyHandler = { request in
            if request.url!.path.hasSuffix("/agents") {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (200, #"{"agents":[{"id":"old","name":"old"}]}"#)
            }
            return (200, "{}")
        }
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
        transport.statusBodyHandler = { request in
            if request.url!.path == "/api/messages", request.httpMethod == "POST" {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (403, #"{"error":"denied"}"#)
            }
            return (200, "{}")
        }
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
        #expect(store.composerText.isEmpty)
        #expect(store.composerAttachments.isEmpty)
        let pending = store.pendingOutgoing.values.first
        #expect(pending?.content == "draft A")
        #expect(pending?.attachments.count == 1)
        #expect(pending?.isSending == false)
        if let id = pending?.id { store.editPendingMessage(id) }
        #expect(store.composerText == "draft A")
        #expect(store.composerAttachments.count == 1)
    }

    @Test("Late photo loading targets the original session and ignores retired identities")
    func latePhoto() async {
        let store = makeStore()
        let key = store.activeSessionKey!
        let generation = store.loginGeneration
        transport.statusBodyHandler = { _ in (200, "{}") }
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

    @Test("A failed native endpoint remains retryable when its sibling succeeds")
    func partialNativeDomains() async {
        let store = makeStore()
        let requests = AuditRequests()
        transport.statusBodyHandler = { request in
            await requests.record(request)
            if request.url?.path == "/api/work-items" { return (403, #"{"error":"forbidden"}"#) }
            return (200, #"{"automations":[{"id":"loaded","name":"已读取"}]}"#)
        }
        await store.loadAutomationsAndWorkItemsIfNeeded()
        #expect(store.domainErrors["workItems"]?.hasPrefix("加载工作项失败") == true)
        // The loader's key is the one the platform hub shows; a preview error stays off it.
        store.domainErrors["file:web:home/a.md"] = "文件已被移动或删除"
        #expect(PlatformHubView.overviewErrorKeys(in: store.domainErrors) == [PlatformDomainKey.workItems])
        store.domainErrors["file:web:home/a.md"] = nil
        #expect(store.platformToast == nil)
        #expect(!store.refreshCoalescer.isFresh("workItems", ttl: 30))
        #expect(store.sharedData.automationsStore.items.map(\.id) == ["loaded"])
        #expect(store.sharedData.automationsStore.overviewError == nil)
        await store.loadAutomationsAndWorkItemsIfNeeded()
        let paths = await requests.paths
        #expect(paths.filter { $0 == "/api/work-items" }.count == 2)
        #expect(paths.filter { $0 == "/api/automations" }.count == 1)
        #expect(store.sharedData.automationsStore.items.map(\.id) == ["loaded"])
    }

    @Test("Signout unregisters APNs using the old client before logout")
    func unregisterPush() async {
        let store = makeStore()
        store.sharedData.pushController = testPushController(store, directory: store.stateCacheDirectory)
        let requests = AuditRequests()
        transport.statusBodyHandler = { request in
            await requests.record(request)
            return (200, #"{"success":true}"#)
        }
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

    @Test("Scheme inference uses HTTP for private hosts and HTTPS for public hosts")
    func secureServerDefaults() {
        let store = makeStore()
        for host in ["claw.example.com:8443", "203.0.113.1:8080"] {
            #expect(store.normalizeServerURL(host) == "https://\(host)")
        }
        for host in ["10.0.0.1:3000", "localhost:8080", "[::1]:8443"] {
            #expect(store.normalizeServerURL(host) == "http://\(host)")
        }
        #expect(store.normalizeServerURL(" http://localhost:3000/ ") == "http://localhost:3000")
    }
    @Test("Logout preserves own and other identities' persisted drafts with or without iCloud", arguments: [true, false])
    func logoutPreservesDrafts(cloudEnabled: Bool) async throws {
        let cloud = InMemoryKeyValueCloudStore()
        let store = makeStore(cloudStore: cloud, cloudEnabled: cloudEnabled)
        transport.statusBodyHandler = { _ in (200, "{}") }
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

    @Test("Legacy drafts migrate once at identity activation only with positive ownership evidence, preserving newer namespaced data")
    func migrateLegacyDrafts() throws {
        let defaults = TestDefaults.suite(named: "hc-migration-\(UUID())")!
        let namespace = AppStore.namespace(serverURL: "https://a.example.com", username: "alice")
        let bobNamespace = AppStore.namespace(serverURL: "https://b.example.com", username: "bob")
        let legacyKey = SessionAddress.runtimeJid(workspaceJid: "web:same", sessionId: "same")
        let otherKey = bobNamespace + "::other"
        let drafts = [legacyKey: SyncedDraft(text: "legacy", updatedAt: 10),
                      namespace + "::collision": SyncedDraft(text: "newer", updatedAt: 20),
                      "collision": SyncedDraft(text: "older", updatedAt: 10),
                      otherKey: SyncedDraft(text: "other", updatedAt: 10)]
        defaults.set(try JSONEncoder().encode(drafts), forKey: AppStore.localDraftsDefaultsKey)
        defaults.set("alice", forKey: "\(AppStore.lastUserIdDefaultsKey).\(namespace)")
        defaults.set("bob", forKey: "\(AppStore.lastUserIdDefaultsKey).\(bobNamespace)")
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

    @Test("Only explicitly owned legacy cloud drafts migrate on import")
    func migrateCloudDrafts() {
        let cloud = InMemoryKeyValueCloudStore()
        let store = makeStore(cloudStore: cloud)
        let key = store.activeSessionKey!
        CloudSyncEngine(store: cloud).saveSnapshot(CloudSyncSnapshot(drafts: [key: SyncedDraft(text: "cloud legacy")]))
        store.syncWithCloudNow(showFeedback: false)
        #expect(store.draftsBySessionKey[key] == nil)
        let engine = CloudSyncEngine(store: cloud)
        #expect(store.draftsBySessionKey[store.draftKey(key)] == nil)
        #expect(engine.loadRemoteSnapshot()?.drafts[key]?.text == "cloud legacy")
        #expect(engine.loadRemoteSnapshot()?.draftOwnerUserIds?[key] == nil)
        engine.saveSnapshot(CloudSyncSnapshot(
            drafts: [key: SyncedDraft(text: "cloud legacy")], draftOwnerUserIds: [key: "alice"]
        ))
        store.syncWithCloudNow(showFeedback: false)
        #expect(store.draftsBySessionKey[store.draftKey(key)]?.text == "cloud legacy")
        #expect(engine.loadRemoteSnapshot()?.draftOwnerUserIds?[store.draftKey(key)] == "alice")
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

    @Test("Absent optional native endpoints do not show errors or toasts", arguments: [404, 405])
    func unsupportedDomains(status: Int) async {
        let store = makeStore()
        store.domainErrors["workItems"] = "stale error"
        transport.statusBodyHandler = { _ in (status, #"{"error":"unsupported"}"#) }
        await store.refreshPlatformOverview()
        #expect(store.domainErrors.isEmpty)
        #expect(store.platformToast == nil)
        #expect(store.refreshCoalescer.isFresh("workItems", ttl: 30))
    }

    @Test("Batch refresh aggregates real failures into one readable summary")
    func platformFailureSummary() async {
        let store = makeStore()
        transport.statusBodyHandler = { _ in (500, #"{"error":"unavailable"}"#) }
        await store.refreshPlatformOverview()
        #expect(Set(store.domainErrors.keys) == ["workItems"])
        #expect(store.domainErrors["workItems"]?.hasPrefix("加载工作项失败") == true)
        #expect(store.sharedData.automationsStore.overviewError?.hasPrefix("加载自动化失败") == true)
        #expect(store.platformToast?.hasPrefix("部分平台数据加载失败：") == true)
        #expect(store.platformToast?.contains("自动化") == true)
        #expect(store.platformToast?.contains("workItems") == false)
    }

    @Test("Late ASR status cannot overwrite the next identity")
    func lateASRStatus() async throws {
        let suite = "hc-audit-voice-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        let environment = AppEnvironment(keychain: AuditCredentials(), userDefaults: defaults,
                                         cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false,
                                         enableWebSocket: false, registerAsActive: false, wireSystemServices: false)
        let previous = environment.enterDemoSession()
        let url = try #require(URL(string: "https://claw.example.com"))
        previous.store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "voice-test", transport: transport)
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            released.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
        }
        transport.statusBodyHandler = { request in
            if request.url?.path == "/api/audio/transcribe/status" {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (200, #"{"configured":true,"model":"old-model"}"#)
            }
            return (200, "{}")
        }
        let load = Task { await previous.refreshVoiceTranscriptionStatus() }
        var arrivals = started.stream.makeAsyncIterator()
        try #require(await arrivals.next() != nil)
        let next = environment.enterDemoSession()
        let nextStatus = next.voiceTranscriptionStatus
        released.continuation.finish()
        await load.value
        #expect(previous.isClosed)
        #expect(!previous.voiceTranscriptionStatus.configured)
        #expect(previous.voiceTranscriptionStatus.model == nil)
        #expect(next.voiceTranscriptionStatus == nextStatus)
        #expect(nextStatus.model == "demo-whisper")
    }

    @Test("语音上传透传成功和失败，切账号后拒绝迟到的转写结果")
    func voiceUploadStaysBoundToRequestingAccount() async throws {
        let suite = "hc-audit-voice-upload-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            released.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
        }
        let environment = AppEnvironment(keychain: AuditCredentials(), userDefaults: defaults,
                                         cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false,
                                         enableWebSocket: false, registerAsActive: false, wireSystemServices: false)
        let account = environment.enterDemoSession()
        let url = try #require(URL(string: "https://claw.example.com"))
        account.store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "voice-test", transport: transport)
        let wav = PCM16WAVEncoder.encodeWAV(samples: [0.25, -0.25])
        transport.statusBodyHandler = { request in
            #expect(request.url?.path == "/api/audio/transcribe")
            #expect(request.httpMethod == "POST")
            return (200, #"{"text":" 成功转写 "}"#)
        }
        let text = try await account.transcribeVoiceAudio(wavData: wav, language: "zh", prompt: nil)
        #expect(text == "成功转写")

        transport.statusBodyHandler = { _ in (503, #"{"error":"暂不可用"}"#) }
        do {
            _ = try await account.transcribeVoiceAudio(wavData: wav, language: nil, prompt: nil)
            Issue.record("服务端失败不应返回转写内容")
        } catch let error as HappyClawAPIError {
            #expect(error.statusCode == 503)
        }

        transport.statusBodyHandler = { _ in
            started.continuation.yield(())
            for await _ in released.stream { break }
            return (200, #"{"text":"旧账号文本"}"#)
        }
        let delayed = Task { try await account.transcribeVoiceAudio(wavData: wav, language: nil, prompt: nil) }
        var arrivals = started.stream.makeAsyncIterator()
        try #require(await arrivals.next() != nil)
        let replacement = environment.enterDemoSession()
        released.continuation.finish()
        do {
            _ = try await delayed.value
            Issue.record("已结束的账号会话不得返回转写内容")
        } catch is CancellationError {
            #expect(account.isClosed)
            #expect(environment.currentSession === replacement)
        }
    }

    @Test("Pending sends appear immediately, keep newer drafts and retry with the same attachments and key")
    func optimisticSendAndRetry() async throws {
        let store = makeStore()
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        transport.statusBodyHandler = { request in
            if request.url!.path == "/api/messages" {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (500, #"{"error":"offline"}"#)
            }
            return (200, "{}")
        }
        store.composerText = "original"
        store.addComposerAttachment(OutgoingImageAttachment(data: "aGVsbG8=", mimeType: "image/png"))
        let send = Task { await store.sendCurrentDraft(mode: .steer) }
        for await _ in started.stream { break }
        let pending = try #require(store.pendingOutgoing.values.first)
        #expect(store.activeMessages.contains { $0.id == pending.id && $0.deliveryStatus == "sending" })
        #expect(UUID(uuidString: pending.id) != nil)
        #expect(pending.attachments.count == 1)
        store.composerText = "newer draft"
        released.continuation.yield(())
        #expect(await send.value == false)
        #expect(store.composerText == "newer draft")
        #expect(store.activeMessages.contains { $0.id == pending.id && $0.deliveryStatus == "failed" })
        transport.statusBodyHandler = { request in
            if request.url!.path == "/api/messages" {
                // URLSession may supply the body via a stream; API transport tests cover its encoding.
                return (200, #"{"messageId":"sent","timestamp":"2026-12-06T10:00:00Z","disposition":"steered"}"#)
            }
            return (200, #"{"items":[]}"#)
        }
        await store.retryPendingMessage(pending.id)
        #expect(store.pendingOutgoing.isEmpty)
        #expect(store.messagesBySessionKey[pending.sessionKey]?.last?.attachments?.count == 1)
        #expect(store.composerText == "newer draft")
    }

    @Test("Agent failures promote streamed text and tool-only traces into interrupted history", arguments: [true, false])
    func interruptedReply(text: Bool) async throws {
        let store = makeStore()
        let key = store.activeSessionKey!
        await store.handleSocketEventCommitted(.runStarted(chatJid: key, runId: "run-failed"))
        if text { store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "partial"))) }
        await store.handleSocketEventCommitted(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "tool_use_start", toolUseId: "tool", toolName: "Bash", toolInputSummary: "run command")))
        await store.handleSocketEventCommitted(.agentError(chatJid: key, message: "provider failed"))
        let reply = try #require(store.activeMessages.last)
        #expect(reply.content == (text ? "partial" : ""))
        #expect(reply.steps?.contains { $0.toolUseId == "tool" } == true)
        #expect(store.interruptedReplyErrors[reply.id] == "provider failed")
        #expect(!store.activeReducer.isStreaming)
        #expect(store.activeReducer.steps.isEmpty)
    }

    @Test("Model writes update optimistically, reject duplicates, roll back on failure and preserve supported effort")
    func modelSelectionFailureAndEffort() async throws {
        let store = makeStore()
        let key = store.activeSessionKey!
        store.applyModelSelectionState(HappyClawFixtures.demoModelSelectionState, workspaceJid: "web:same", sessionKey: key)
        let original = store.modelSummaryBySessionKey[key]
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        transport.statusBodyHandler = { _ in
            started.continuation.yield(())
            for await _ in released.stream { break }
            return (500, #"{"error":"model failed"}"#)
        }
        let option = ModelOptionItem(model: "next", displayName: "Next", efforts: ["medium", "high"], defaultEffort: "medium")
        let selecting = Task { await store.selectModel(option) }
        for await _ in started.stream { break }
        #expect(store.isUpdatingModelSelection)
        #expect(store.activeModelSummary.model == "next")
        #expect(store.activeModelSummary.effort == "high")
        #expect(await store.selectModel(option) == false)
        #expect(store.activeModelSummary.model == "next")
        released.continuation.yield(())
        #expect(await selecting.value == false)
        #expect(store.modelSummaryBySessionKey[key] == original)
        #expect(store.modelUpdateError != nil)
        #expect(!store.isUpdatingModelSelection)
        // 重试仍走注入的 HTTP 客户端，不能复用上面的阻塞和失败响应。
        transport.handler = { request in
            let requestData = try #require(request.httpBody)
            let body = try #require(try JSONSerialization.jsonObject(with: requestData) as? [String: Any])
            let response: [String: Any] = [
                "selectedModelConfigId": body["modelConfigId"] ?? NSNull(),
                "selectedModel": body["model"] ?? NSNull(),
                "selectedEffort": body["effort"] ?? NSNull(),
                "options": [],
            ]
            let data = try JSONSerialization.data(withJSONObject: response)
            return StubHTTPTransport.response(for: request, data: data)
        }
        #expect(await store.selectEffort("high"))
        #expect(await store.selectModel(option))
        #expect(store.activeModelSummary.effort == "high")
        let limited = ModelOptionItem(model: "limited", displayName: "Limited", efforts: ["low"], defaultEffort: "low")
        #expect(await store.selectModel(limited))
        #expect(store.activeModelSummary.effort == "low")
    }

    @Test("Sibling effort switching uses the same serialized, rollback-safe model mutation")
    func siblingEffortFailurePreservesSelection() async throws {
        let store = makeStore()
        let low = ModelOptionItem(model: "custom-model-low", displayName: "Low", modelConfigId: "conn", efforts: [])
        let high = ModelOptionItem(model: "custom-model-high", displayName: "High", modelConfigId: "conn", efforts: ["high"], defaultEffort: "high")
        let selection = SessionModelSelectionState(selectedModelConfigId: "conn", selectedModel: high.model,
            selectedEffort: "high", defaultModelConfigId: "conn", defaultModel: high.model,
            defaultEffort: "high", options: [low, high])
        let key = try #require(store.activeSessionKey)
        store.applyModelSelectionState(selection, workspaceJid: "web:same", sessionKey: key)
        let confirmed = store.activeModelSummary
        let target = try #require(selection.effortSwitchTargets.first { $0.effort == "low" })
        #expect(!target.passEffort)
        transport.statusBodyHandler = { _ in (500, #"{"error":"switch failed"}"#) }
        await store.applyEffortTarget(target, in: selection)
        #expect(store.activeModelSummary == confirmed)
        #expect(store.modelUpdateError != nil)
        #expect(!store.isUpdatingModelSelection)
        transport.statusBodyHandler = { _ in
            (200, #"{"selectedModelConfigId":"conn","selectedModel":"\#(low.model)","selectedEffort":null,"options":[]}"#)
        }
        await store.applyEffortTarget(target, in: selection)
        #expect(store.activeModelSummary.model == low.model)
        #expect(store.activeModelSummary.effort == nil)
    }

    @Test("Failed pairing and password server switches preserve identity, socket, draft and credentials", arguments: [true, false])
    func failedServerSwitch(pairing: Bool) async throws {
        let store = makeStore()
        try store.keychain.save(ServerCredentials(serverURL: store.serverURLString, username: "alice", sessionToken: "old-token"))
        let generation = store.loginGeneration
        let client = store.apiClient
        store.wsConnected = true
        store.composerText = "keep draft"
        transport.statusBodyHandler = { _ in (403, #"{"error":"expired"}"#) }
        if pairing {
            let link = try #require(HCPairingLink.parse("happyclaw://pair?server=https%3A%2F%2Fb.example.com&code=expired-pair-code-123456"))
            await store.redeemPairingLink(link)
        } else {
            await store.signIn(serverURL: "https://b.example.com", username: "bob", password: "bad")
        }
        #expect(store.loginGeneration == generation)
        #expect(store.apiClient === client)
        #expect(store.connectionState == .connected(demo: false))
        #expect(store.serverURLString == "https://a.example.com")
        #expect(store.keychain.load()?.sessionToken == "old-token")
        #expect(store.wsConnected && store.composerText == "keep draft")
        #expect(store.authError != nil)
        #expect(!store.isSwitchingServer)
    }

    @Test("Successful pairing retires the old identity only after validation; stale pairing cannot log in", arguments: [true, false])
    func stagedPairingCommit(commit: Bool) async throws {
        let store = makeStore()
        let originalGeneration = store.loginGeneration
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        let requests = AuditRequests()
        transport.statusBodyHandler = { request in
            await requests.record(request)
            if request.url!.path == "/api/auth/pair-codes/redeem" {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (200, #"{"success":true,"session_token":"new-token","user":{"id":"bob","username":"bob","role":"admin","status":"active"}}"#)
            }
            if request.url!.path == "/api/groups" { return (200, #"{"groups":{}}"#) }
            return (200, "{}")
        }
        let link = try #require(HCPairingLink.parse("happyclaw://pair?server=https%3A%2F%2Fb.example.com&code=new-pair-code-123456"))
        let switchTask = Task { await store.redeemPairingLink(link) }
        for await _ in started.stream { break }
        #expect(store.loginGeneration == originalGeneration)
        #expect(store.currentUser?.username == "alice")
        #expect(!(await requests.paths).contains("/api/auth/logout"))
        if !commit { await store.signOut() }
        released.continuation.yield(())
        await switchTask.value
        if commit {
            #expect(store.currentUser?.username == "bob")
            #expect(store.keychain.load()?.sessionToken == "new-token")
            #expect(store.loginGeneration != originalGeneration)
            #expect((await requests.paths).contains("/api/auth/logout"))
        } else {
            #expect(store.currentUser == nil)
            #expect(store.connectionState == .signedOut)
            #expect(store.keychain.load() == nil)
        }
    }

    @Test("Cancel sign-in ignores a late successful response and preserves login form preferences")
    func cancelSignIn() async {
        let store = makeStore()
        await store.signOut()
        store.loginMethod = "password"
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        transport.statusBodyHandler = { _ in
            started.continuation.yield(())
            for await _ in released.stream { break }
            return (200, #"{"success":true,"session_token":"late","user":{"id":"bob","username":"bob","role":"admin","status":"active"}}"#)
        }
        let signIn = Task { await store.signIn(serverURL: "https://b.example.com", username: "bob", password: "password") }
        for await _ in started.stream { break }
        store.cancelAuthentication()
        released.continuation.yield(())
        await signIn.value
        #expect(store.connectionState == .signedOut)
        #expect(store.currentUser == nil)
        #expect(store.loginUsername == "bob" && store.loginMethod == "password")
    }

    @Test("Question answer failures return false, preserve the composer and reuse the failed request on retry")
    func questionAnswerFailure() async throws {
        let store = makeStore()
        store.composerText = "unrelated draft"
        transport.statusBodyHandler = { _ in (500, #"{"error":"answer rejected"}"#) }
        #expect(await store.sendCurrentDraft(overrideText: "selected answer", mode: .queue) == false)
        let failed = try #require(store.pendingOutgoing.values.first)
        #expect(await store.sendCurrentDraft(overrideText: "selected answer", mode: .queue) == false)
        #expect(store.pendingOutgoing.count == 1)
        #expect(store.pendingOutgoing[failed.id]?.content == "selected answer")
        #expect(store.composerText == "unrelated draft")
    }

    @Test("A loading session stays marked until hydration finishes, and captured reset targets remain stable")
    func sessionLoadingAndResetTarget() async throws {
        let store = makeStore()
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        transport.statusBodyHandler = { request in
            if request.url!.path.hasSuffix("/hydrate") {
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (200, #"{"messages":[],"hasMore":false,"followUps":[]}"#)
            }
            return (200, "{}")
        }
        let selecting = Task { await store.selectSession(workspaceJid: "web:same", sessionId: "loading") }
        for await _ in started.stream { break }
        let key = try #require(store.activeSessionKey)
        #expect(store.loadingMessageKeys.contains(key))
        released.continuation.yield(())
        await selecting.value
        #expect(!store.loadingMessageKeys.contains(key))
        store.connectionState = .connected(demo: true)
        store.messagesBySessionKey[key] = [ChatMessage(id: "message", chatJid: key, sender: "me", senderName: "Me", content: "delete target", timestamp: "2026-12-06T10:00:00Z", isFromMe: false)]
        store.selectedSessionId = "other"
        let other = store.activeSessionKey!
        store.messagesBySessionKey[other] = [ChatMessage(id: "other", chatJid: other, sender: "me", senderName: "Me", content: "keep", timestamp: "2026-12-06T10:00:00Z", isFromMe: false)]
        await store.clearActiveHistory(sessionKey: key)
        #expect(store.messagesBySessionKey[key]?.isEmpty == true)
        #expect(store.messagesBySessionKey[other]?.count == 1)
    }

    @Test("Opening a session from the list selects it before the push, shows loading at once and loads it once")
    func beginSelectingSessionIsSynchronous() async throws {
        let store = makeStore()
        let target = SessionAddress.runtimeJid(workspaceJid: "web:other", sessionId: "next")
        store.draftsBySessionKey[store.draftKey(target)] = SyncedDraft(text: "next draft")
        store.composerText = "previous draft"
        let hydrateCount = LockedCounter()
        let started = AsyncStream.makeStream(of: Void.self)
        let released = AsyncStream.makeStream(of: Void.self)
        transport.statusBodyHandler = { request in
            if request.url!.path.hasSuffix("/hydrate") {
                hydrateCount.increment()
                started.continuation.yield(())
                for await _ in released.stream { break }
                return (200, #"{"messages":[{"id":"m1","chat_jid":"web:other#agent:next","sender":"u","sender_name":"U","content":"hello","timestamp":"2026-12-07T10:00:00Z","is_from_me":false}],"hasMore":false,"followUps":[]}"#)
            }
            return (200, "{}")
        }

        // Synchronous: the first frame of the pushed chat already belongs to the tapped session.
        store.beginSelectingSession(workspaceJid: "web:other", sessionId: "next")
        #expect(store.activeSessionKey == target)
        #expect(store.composerText == "next draft")
        #expect(store.loadingMessageKeys.contains(target))
        #expect(store.chatError == nil)

        for await _ in started.stream { break }
        // The destination's own selection (or a second tap) joins the running load.
        await store.selectSession(workspaceJid: "web:other", sessionId: "next")
        #expect(store.loadingMessageKeys.contains(target))
        released.continuation.yield(())
        let hydrationDeadline = ContinuousClock.now + .seconds(10)
        while store.loadingMessageKeys.contains(target) && ContinuousClock.now < hydrationDeadline {
            let remaining = hydrationDeadline - ContinuousClock.now
            let seconds = max(0.01, Double(remaining.components.seconds) + Double(remaining.components.attoseconds) / 1e18)
            let gate = LockedBox(false)
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resumeOnce: @Sendable () -> Void = {
                    if gate.withLock({ if $0 { return false }; $0 = true; return true }) {
                        continuation.resume()
                    }
                }
                let timeout = DispatchWorkItem(block: resumeOnce)
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + seconds, execute: timeout)
                withObservationTracking {
                    _ = store.loadingMessageKeys.contains(target)
                } onChange: {
                    resumeOnce()
                }
            }
        }
        #expect(!store.loadingMessageKeys.contains(target))
        #expect(store.sessionContentLoadsInFlight.isEmpty)
        #expect(hydrateCount.value == 1)
        #expect(store.messagesBySessionKey[target]?.map(\.id) == ["m1"])

        // Tapping the session that is already open neither reloads nor resets the composer.
        store.composerText = "typing"
        store.beginSelectingSession(workspaceJid: "web:other", sessionId: "next")
        #expect(store.composerText == "typing")
        #expect(!store.loadingMessageKeys.contains(target))
        #expect(hydrateCount.value == 1)
    }

    @Test("A selection that cannot load (signed out of the server) does not leave the chat stuck on loading")
    func selectionWithoutClientClearsLoading() async {
        let store = makeStore()
        store.beginSelectingSession(workspaceJid: "web:other", sessionId: "next")
        let target = SessionAddress.runtimeJid(workspaceJid: "web:other", sessionId: "next")
        #expect(store.loadingMessageKeys.contains(target))
        store.apiClient = nil
        await store.loadSessionContent(workspaceJid: "web:other", sessionId: "next", key: target, generation: store.loginGeneration)
        #expect(!store.loadingMessageKeys.contains(target))
    }

    /// A session with an unsent message whose photo the outbox keeps only on disk, and a loader
    /// that holds the read open until the test releases it.
    private func makeStoreWithDiskOnlyOutboxPhoto() -> (store: AppStore, key: String, photo: OutgoingImageAttachment, gate: OutboxReadGate) {
        let store = makeStore()
        store.apiClient = nil
        let key = SessionAddress.runtimeJid(workspaceJid: "web:other", sessionId: "next")
        store.draftsBySessionKey[store.draftKey(key)] = SyncedDraft(text: "retry me")
        let photo = OutgoingImageAttachment(data: "QUFB", mimeType: "image/png", fileName: "outbox.png")
        let ref = OutboxAttachmentRef(id: photo.id, type: photo.type, mimeType: photo.mimeType, fileName: photo.fileName, fileKey: "next-0")
        store.pendingOutgoing["pending-1"] = PendingOutgoingMessage(
            id: "pending-1", sessionKey: key, content: "retry me", attachments: [],
            persistedAttachmentRefs: [ref], mode: .queue, timestamp: "2026-12-07T10:00:00Z",
            isSending: false, draftText: "retry me"
        )
        let gate = OutboxReadGate(result: [photo])
        store.loadOutboxAttachmentsForSelection = { _, _ in await gate.read() }
        return (store, key, photo, gate)
    }

    @Test("Opening a session hydrates disk outbox photo onto the pending bubble without injecting into composer")
    func outboxAttachmentsRestoreOnSelection() async {
        let (store, key, photo, gate) = makeStoreWithDiskOnlyOutboxPhoto()
        store.applySessionSelection(workspaceJid: "web:other", sessionId: "next", switchToChat: false)
        #expect(store.composerAttachments.isEmpty)
        let load = Task { await store.loadSessionContent(workspaceJid: "web:other", sessionId: "next", key: key, generation: store.loginGeneration) }
        await gate.waitUntilReading()
        // A second selection of the same session joins the running load instead of reading again.
        await store.loadSessionContent(workspaceJid: "web:other", sessionId: "next", key: key, generation: store.loginGeneration)
        gate.release()
        await load.value
        #expect(gate.readCount == 1)
        #expect(store.composerAttachments.isEmpty)
        #expect(store.attachmentsBySessionKey[key] == nil)
        #expect(store.pendingOutgoing["pending-1"]?.attachments == [photo])
        #expect(store.sessionContentLoadsInFlight.isEmpty)
        store.editPendingMessage("pending-1")
        #expect(store.composerAttachments == [photo])
    }

    @Test("An outbox photo read back after the user left the session hydrates only the pending bubble, not the open composer")
    func outboxAttachmentsRestoreAfterSwitchingAway() async {
        let (store, key, photo, gate) = makeStoreWithDiskOnlyOutboxPhoto()
        store.applySessionSelection(workspaceJid: "web:other", sessionId: "next", switchToChat: false)
        let load = Task { await store.loadSessionContent(workspaceJid: "web:other", sessionId: "next", key: key, generation: store.loginGeneration) }
        await gate.waitUntilReading()
        let elsewhere = OutgoingImageAttachment(data: "QkJC", mimeType: "image/png", fileName: "elsewhere.png")
        store.applySessionSelection(workspaceJid: "web:other", sessionId: "else", switchToChat: false)
        store.composerAttachments = [elsewhere]
        gate.release()
        await load.value
        #expect(store.composerAttachments == [elsewhere])
        #expect(store.attachmentsBySessionKey[key] == nil)
        #expect(store.pendingOutgoing["pending-1"]?.attachments == [photo])

        store.applySessionSelection(workspaceJid: "web:other", sessionId: "next", switchToChat: false)
        #expect(store.composerAttachments.isEmpty)
        store.editPendingMessage("pending-1")
        #expect(store.composerAttachments == [photo])
    }

    @Test("A photo the user adds while the outbox photo is being read stays untouched until Edit merges both")
    func outboxAttachmentsRestoreKeepsUserAdditions() async {
        let (store, key, photo, gate) = makeStoreWithDiskOnlyOutboxPhoto()
        store.applySessionSelection(workspaceJid: "web:other", sessionId: "next", switchToChat: false)
        let load = Task { await store.loadSessionContent(workspaceJid: "web:other", sessionId: "next", key: key, generation: store.loginGeneration) }
        await gate.waitUntilReading()
        let added = OutgoingImageAttachment(data: "Q0ND", mimeType: "image/png", fileName: "added.png")
        store.addComposerAttachment(added)
        gate.release()
        await load.value
        #expect(store.composerAttachments == [added])
        #expect(store.attachmentsBySessionKey[key] == [added])
        #expect(store.pendingOutgoing["pending-1"]?.attachments == [photo])
        store.editPendingMessage("pending-1")
        #expect(store.composerAttachments == [added, photo])
    }

    @Test("MFA server switch keeps the old identity and challenge after failure, then commits the validated new session")
    func stagedMFASwitch() async {
        let store = makeStore()
        let generation = store.loginGeneration
        transport.statusBodyHandler = { request in
            if request.url!.path == "/api/auth/login" { return (200, #"{"mfa_required":true,"challenge":"challenge"}"#) }
            return (401, #"{"error":"invalid code"}"#)
        }
        await store.signIn(serverURL: "https://b.example.com", username: "bob", password: "password")
        #expect(store.loginGeneration == generation)
        #expect(store.currentUser?.username == "alice")
        #expect(store.mfaChallenge == "challenge")
        await store.submitTwoFactor(code: "bad")
        #expect(store.loginGeneration == generation)
        #expect(store.mfaChallenge == "challenge")
        transport.statusBodyHandler = { request in
            if request.url!.path == "/api/auth/login/2fa" {
                #expect(request.url?.host == "b.example.com")
                return (200, #"{"session_token":"new-token","user":{"id":"bob","username":"bob","role":"admin","status":"active"}}"#)
            }
            if request.url!.path == "/api/groups" { return (200, #"{"groups":{}}"#) }
            return (200, "{}")
        }
        await store.submitTwoFactor(code: "123456")
        #expect(store.currentUser?.username == "bob")
        #expect(store.loginGeneration != generation)
        #expect(store.mfaChallenge == nil)
    }

    @Test("Every session switch and failed-message retry ends the current dictation lifecycle and clears errors")
    func dictationLifecycle() async throws {
        let suite = "hc-audit-dictation-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        defer { defaults.removePersistentDomain(forName: suite) }
        let environment = AppEnvironment(keychain: AuditCredentials(), userDefaults: defaults,
                                         cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false,
                                         enableWebSocket: false, registerAsActive: false, wireSystemServices: false)
        let account = environment.enterDemoSession()
        let scene = environment.makeSceneSession()
        let dictation = scene.voiceDictation
        dictation.state = .recording
        dictation.presentError("系统听写失败，请重试。")
        #expect(dictation.errorMessage == "系统听写失败，请重试。")
        scene.selectedSessionId = "other"
        #expect(dictation.state == .idle)
        #expect(dictation.errorMessage == nil)

        dictation.state = .transcribing
        dictation.presentError("网络异常")
        scene.selectedWorkspaceJid = "web:other"
        #expect(dictation.state == .idle)
        #expect(dictation.errorMessage == nil)

        let url = try #require(URL(string: "https://claw.example.com"))
        account.store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "voice-test", transport: transport)
        transport.statusBodyHandler = { _ in (500, #"{"error":"offline"}"#) }
        scene.selectedWorkspaceJid = "web:home"
        scene.selectedSessionId = "main"
        scene.composerText = "draft"
        dictation.state = .recording
        dictation.presentError("识别失败")
        #expect(await scene.sendCurrentDraft() == false)
        #expect(dictation.state == .idle)
        #expect(dictation.errorMessage == nil)

        let pending = try #require(account.store.pendingOutgoing.values.first)
        dictation.state = .recording
        dictation.presentError("重试前错误")
        await scene.retryPendingMessage(pending.id)
        #expect(dictation.state == .idle)
        #expect(dictation.errorMessage == nil)
    }

    @Test("Dictation error banner auto-dismisses, resets on newer errors, and supports manual dismissal")
    func dictationErrorAutoDismissAndReset() async throws {
        // 1. Deterministic sleeper verifies generation guard: an older timer completing never clears a newer error.
        let gate = DictationSleepGate()
        let controlled = ComposerVoiceDictation(
            errorAutoDismissDuration: .seconds(4),
            errorDismissSleep: { _ in
                await gate.wait()
            }
        )
        controlled.presentError("系统听写失败，请重试。")
        #expect(controlled.errorMessage == "系统听写失败，请重试。")
        await gate.waitForCount(1)

        controlled.presentError("第二次错误")
        #expect(controlled.errorMessage == "第二次错误")
        await gate.waitForCount(2)

        // Complete the first (stale) timer without throwing — generation guard must preserve the newer error.
        await gate.resumeFirst()
        await Task.yield()
        #expect(controlled.errorMessage == "第二次错误")

        // Complete the second (active) timer — error clears cleanly.
        await gate.resumeFirst()
        for _ in 0 ..< 50 where controlled.errorMessage != nil {
            await Task.yield()
        }
        #expect(controlled.errorMessage == nil)

        // Manual dismissal clears immediately without waiting for timeout.
        controlled.presentError("可手动关闭的错误")
        #expect(controlled.errorMessage == "可手动关闭的错误")
        controlled.dismissError()
        #expect(controlled.errorMessage == nil)
        await gate.resumeAll()

        // Blank/whitespace errors are normalized away instead of rendering an empty red badge.
        controlled.presentError("   \n ")
        #expect(controlled.errorMessage == nil)

        // 2. Programmatic partial-transcript write right before failure must NOT trigger immediate dismissal
        //    when SwiftUI fires `onChange(of: composerText)` on the next tick; only a genuine user edit dismisses it.
        var composerText = ""
        controlled.emitDictatedText("你好世界") { next in
            composerText = next
        }
        controlled.failAndCancel("系统听写失败，请重试。")
        #expect(controlled.errorMessage == "系统听写失败，请重试。")
        controlled.handleComposerTextChanged(from: "", to: composerText)
        #expect(controlled.errorMessage == "系统听写失败，请重试。")
        controlled.handleComposerTextChanged(from: composerText, to: composerText + "！")
        #expect(controlled.errorMessage == nil)
        await gate.resumeAll()

        // 3. Real Task.sleep default path auto-dismisses after the configured duration.
        let realTimed = ComposerVoiceDictation(errorAutoDismissDuration: .milliseconds(30))
        realTimed.presentError("系统听写失败，请重试。")
        #expect(realTimed.errorMessage == "系统听写失败，请重试。")
        await realTimed.waitForPendingErrorDismiss()
        #expect(realTimed.errorMessage == nil)
    }

    @Test("Streaming elapsed formatter formats negative, seconds, minutes, and hours consistently")
    func streamingElapsedFormatter() {
        #expect(HCStreamingElapsedFormatter.format(seconds: -5) == "0:00")
        #expect(HCStreamingElapsedFormatter.format(seconds: 0) == "0:00")
        #expect(HCStreamingElapsedFormatter.format(seconds: 5) == "0:05")
        #expect(HCStreamingElapsedFormatter.format(seconds: 59) == "0:59")
        #expect(HCStreamingElapsedFormatter.format(seconds: 62) == "1:02")
        #expect(HCStreamingElapsedFormatter.format(seconds: 600) == "10:00")
        #expect(HCStreamingElapsedFormatter.format(seconds: 3661) == "1:01:01")
    }

    @Test("Composer and queued follow-up layout policy prevents keyboard clipping, avoids blank voids, and scales width/lines adaptively (Issue #33)")
    func composerAndQueuedFollowUpLayoutPolicy() {
        // 1. Keyboard closed with 1-3 unexpanded items uses intrinsic sizing (no greedy 220pt ScrollView blank void, no verbose footer hint).
        for count in 1 ... 3 {
            let sizing = HCComposerLayoutPolicy.queuedListSizing(
                itemCount: count,
                isKeyboardActive: false,
                hasExpandedOrEditingItem: false
            )
            #expect(sizing.usesScrollView == false)
            #expect(sizing.fixedHeight == nil)
            #expect(sizing.showFooterHint == false)
        }

        // 2. Keyboard closed with >3 items or an expanded/editing row scrolls with explicit bounded height.
        let closedMany = HCComposerLayoutPolicy.queuedListSizing(
            itemCount: 5,
            isKeyboardActive: false,
            hasExpandedOrEditingItem: false
        )
        #expect(closedMany.usesScrollView == true)
        #expect(closedMany.fixedHeight == 216)
        #expect(closedMany.showFooterHint == false)

        // 3. Keyboard open with 1 item uses intrinsic sizing so it can NEVER be crushed to ~12pt.
        let kbSingle = HCComposerLayoutPolicy.queuedListSizing(
            itemCount: 1,
            isKeyboardActive: true,
            hasExpandedOrEditingItem: false
        )
        #expect(kbSingle.usesScrollView == false)
        #expect(kbSingle.fixedHeight == nil)
        #expect(kbSingle.showFooterHint == false)

        // 4. Keyboard open with 2+ items uses explicit non-zero ScrollView height (never collapses to 0/12pt).
        let kbTwo = HCComposerLayoutPolicy.queuedListSizing(
            itemCount: 2,
            isKeyboardActive: true,
            hasExpandedOrEditingItem: false
        )
        #expect(kbTwo.usesScrollView == true)
        #expect((kbTwo.fixedHeight ?? 0) >= 72 && (kbTwo.fixedHeight ?? 0) <= 128)
        #expect(kbTwo.showFooterHint == false)

        // 5. Slim empty composer starts compact (1...8 lines, 40pt resting / 44pt editing) and adapts cleanly with keyboard + queue.
        #expect(HCComposerLayoutPolicy.composerLineLimit(isKeyboardActive: false, hasQueuedItems: false) == (1 ... 8))
        #expect(HCComposerLayoutPolicy.composerLineLimit(isKeyboardActive: false, hasQueuedItems: true) == (1 ... 6))
        #expect(HCComposerLayoutPolicy.composerLineLimit(isKeyboardActive: true, hasQueuedItems: false) == (1 ... 8))
        #expect(HCComposerLayoutPolicy.composerLineLimit(isKeyboardActive: true, hasQueuedItems: true) == (1 ... 5))
        #expect(HCComposerLayoutPolicy.composerTextMinHeight(isKeyboardActive: false, hasQueuedItems: false) == 40)
        #expect(HCComposerLayoutPolicy.composerTextMinHeight(isKeyboardActive: true, hasQueuedItems: true) == 44)
        #expect(HCComposerLayoutPolicy.composerTextMinHeight(isKeyboardActive: true, hasQueuedItems: false) == 44)

        // 6. Adaptive horizontal padding maximizes width on compact/Duo displays while keeping generous margins on regular screens.
        #expect(HCComposerLayoutPolicy.composerHorizontalPadding(isRegularWidth: false, hasVerticalSideToolbar: false) == 8)
        #expect(HCComposerLayoutPolicy.composerHorizontalPadding(isRegularWidth: false, hasVerticalSideToolbar: true) == 6)
        #expect(HCComposerLayoutPolicy.composerHorizontalPadding(isRegularWidth: true, hasVerticalSideToolbar: false) == 20)
        #expect(HCComposerLayoutPolicy.composerMaxWidth >= 900)
    }

    @Test("Same-name file uploads in two worktree sessions stay isolated by agentId and read back their own versions")
    func dualWorktreeFileUploadIsolation() async throws {
        let store = makeStore()

        store.selectedWorkspaceJid = "web:repo"
        store.selectedSessionId = "wt-login"

        actor MockWorktreeFS {
            // Map[agentId ?? "__default__"][relativePath] = file content
            var filesByScope: [String: [String: String]] = [:]
            var uploadAgentIds: [String?] = []

            func write(agentId: String?, path: String, content: String) {
                uploadAgentIds.append(agentId)
                let scope = agentId ?? "__default__"
                filesByScope[scope, default: [:]][path] = content
            }

            func list(agentId: String?) -> [(name: String, path: String, size: Int)] {
                let scope = agentId ?? "__default__"
                let entries = filesByScope[scope] ?? [:]
                return entries.keys.sorted().map { p in
                    let name = p.split(separator: "/").last.map(String.init) ?? p
                    return (name: name, path: p, size: entries[p]?.utf8.count ?? 0)
                }
            }

            func read(agentId: String?, path: String) -> String? {
                let scope = agentId ?? "__default__"
                return filesByScope[scope]?[path]
            }

            static func readBody(_ request: URLRequest) -> String {
                if let direct = request.httpBody {
                    return String(data: direct, encoding: .utf8) ?? ""
                }
                guard let stream = request.httpBodyStream else { return "" }
                stream.open()
                defer { stream.close() }
                var collected = Data()
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let count = stream.read(&buf, maxLength: 4096)
                    if count <= 0 { break }
                    collected.append(buf, count: count)
                }
                return String(data: collected, encoding: .utf8) ?? ""
            }

            static func extractMultipartField(_ body: String, name: String) -> String? {
                let marker = "name=\"\(name)\""
                guard let nameRange = body.range(of: marker),
                      let contentStart = body.range(of: "\r\n\r\n", range: nameRange.upperBound..<body.endIndex),
                      let contentEnd = body.range(of: "\r\n--", range: contentStart.upperBound..<body.endIndex)
                else { return nil }
                return String(body[contentStart.upperBound..<contentEnd.lowerBound])
            }

            static func extractFilename(_ body: String) -> String {
                guard let start = body.range(of: "filename=\""),
                      let end = body.range(of: "\"", range: start.upperBound..<body.endIndex)
                else { return "unknown" }
                return String(body[start.upperBound..<end.lowerBound])
            }
        }

        let fs = MockWorktreeFS()

        transport.statusBodyHandler = { request in
            let url = request.url!
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let agentId = comps?.queryItems?.first(where: { $0.name == "agentId" })?.value
            let method = request.httpMethod ?? "GET"

            if method == "POST" && url.path == "/api/groups/web:repo/files" {
                let body = MockWorktreeFS.readBody(request)
                let subpath = MockWorktreeFS.extractMultipartField(body, name: "path") ?? ""
                let filename = MockWorktreeFS.extractFilename(body)
                let content = MockWorktreeFS.extractMultipartField(body, name: "files") ?? ""
                let relPath = subpath.isEmpty ? filename : "\(subpath)/\(filename)"
                await fs.write(agentId: agentId, path: relPath, content: content)
                let json = #"{"files":[{"name":"\#(filename)","path":"\#(relPath)","size":\#(content.utf8.count)}]}"#
                return (200, json)
            }

            if method == "GET" && url.path == "/api/groups/web:repo/files" {
                let items = await fs.list(agentId: agentId)
                let entriesJSON = items.map {
                    #"{"name":"\#($0.name)","path":"\#($0.path)","type":"file","size":\#($0.size)}"#
                }.joined(separator: ",")
                return (200, #"{"files":[\#(entriesJSON)]}"#)
            }

            if method == "GET" && url.path.hasPrefix("/api/groups/web:repo/files/content/") {
                let encoded = String(url.path.dropFirst("/api/groups/web:repo/files/content/".count))
                var base64 = encoded.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
                while base64.count % 4 != 0 { base64.append("=") }
                let decodedPath = Data(base64Encoded: base64).flatMap { String(data: $0, encoding: .utf8) } ?? ""
                if let content = await fs.read(agentId: agentId, path: decodedPath) {
                    return (200, #"{"path":"\#(decodedPath)","content":"\#(content)","size":\#(content.utf8.count)}"#)
                }
                return (404, #"{"error":"File not found"}"#)
            }

            return (200, "{}")
        }

        // 1. Upload failure.log in Worktree A (wt-login) via chat composer path (insertReference: true)
        await store.uploadFileToActiveWorkspace(
            fileName: "failure.log",
            data: Data("login-worktree-v1".utf8),
            mimeType: "text/plain",
            insertReference: true
        )
        #expect(store.composerText.contains(#"@"failure.log""#))
        #expect(store.filesByWorkspace["web:repo"]?.map(\.path) == ["failure.log"])

        // 2. Switch to Worktree B (wt-pay) and upload same-name failure.log with different content
        store.selectedSessionId = "wt-pay"
        store.composerText = ""
        await store.uploadFileToActiveWorkspace(
            fileName: "failure.log",
            data: Data("payment-worktree-v2".utf8),
            mimeType: "text/plain",
            insertReference: true
        )
        #expect(store.composerText.contains(#"@"failure.log""#))

        // 3. Also test subdirectory upload in Worktree B
        await store.uploadFileToActiveWorkspace(
            fileName: "trace.txt",
            data: Data("pay-sub-trace".utf8),
            mimeType: "text/plain",
            subpath: "/logs/",
            insertReference: false
        )

        // 4. Verify each worktree reads back its own version and default workspace root stayed untouched
        let uploadScopes = await fs.uploadAgentIds
        #expect(uploadScopes == ["wt-login", "wt-pay", "wt-pay"])
        #expect(await fs.read(agentId: nil, path: "failure.log") == nil)

        let client = try #require(store.apiClient)
        let loginRead = try await client.fetchFileContent(workspaceJid: "web:repo", sessionId: "wt-login", path: "failure.log")
        let payRead = try await client.fetchFileContent(workspaceJid: "web:repo", sessionId: "wt-pay", path: "failure.log")
        let paySubRead = try await client.fetchFileContent(workspaceJid: "web:repo", sessionId: "wt-pay", path: "logs/trace.txt")
        #expect(loginRead.content == "login-worktree-v1")
        #expect(payRead.content == "payment-worktree-v2")
        #expect(paySubRead.content == "pay-sub-trace")
    }

    @Test("Mid-flight worktree upload still targets originating session and never clobbers the newly active session")
    func midFlightWorktreeUploadDoesNotLeakAcrossSessions() async throws {
        let store = makeStore()

        store.selectedWorkspaceJid = "web:repo"
        store.selectedSessionId = "wt-login"
        store.filesByWorkspace["web:repo"] = [WorkspaceFileEntry(name: "pay-only.swift", path: "pay-only.swift", type: "file")]

        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        let uploadedAgentId = LockedBox<String?>(nil)
        let refreshedAfterSwitch = LockedBox(false)

        transport.statusBodyHandler = { request in
            let url = request.url!
            let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
            let agentId = comps?.queryItems?.first(where: { $0.name == "agentId" })?.value
            if request.httpMethod == "POST" && url.path == "/api/groups/web:repo/files" {
                uploadedAgentId.value = agentId
                started.continuation.yield(())
                for await _ in release.stream { break }
                return (200, #"{"files":[{"name":"late.log","path":"late.log","size":4}]}"#)
            }
            if request.httpMethod == "GET" && url.path == "/api/groups/web:repo/files" {
                refreshedAfterSwitch.value = true
                return (200, #"{"files":[{"name":"login-only.log","path":"login-only.log","size":4}]}"#)
            }
            return (200, "{}")
        }

        let uploadTask = Task {
            await store.uploadFileToActiveWorkspace(
                fileName: "late.log",
                data: Data("late".utf8),
                mimeType: "text/plain",
                insertReference: true
            )
        }
        for await _ in started.stream { break }

        // User switches from wt-login to wt-pay while upload is still in flight
        store.selectedSessionId = "wt-pay"
        store.composerText = "分析支付日志"
        release.continuation.yield(())
        await uploadTask.value

        // Upload targeted wt-login, did not pollute wt-pay composer or overwrite wt-pay file list
        #expect(uploadedAgentId.value == "wt-login")
        #expect(refreshedAfterSwitch.value == false)
        #expect(store.composerText == "分析支付日志")
        #expect(store.filesByWorkspace["web:repo"]?.map(\.path) == ["pay-only.swift"])
    }

    @Test("HCWorkspaceDirectoryLayout emits isolated sibling rows with unique IDs, pagination, and search expansion")
    func workspaceDirectoryLayoutBuilder() {
        let home = WorkspaceGroup(
            jid: "web:home",
            name: "Admin Home",
            folder: "home",
            isHome: true,
            isMyHome: true
        )
        let project = WorkspaceGroup(
            jid: "web:oncall",
            name: "报销财务 Oncall",
            folder: "oncall",
            isHome: false,
            isMyHome: false
        )
        let emptyWs = WorkspaceGroup(
            jid: "web:empty",
            name: "空工作区",
            folder: "empty",
            isHome: false,
            isMyHome: false
        )
        let projectSessions: [SessionInfo] = (1...8).map { i in
            SessionInfo(
                id: "s-\(i)",
                name: "会话 \(i)",
                status: i == 1 ? "running" : "idle",
                createdAt: "2026-12-06T00:00:00Z",
                lastMessagePreview: i == 7 ? "特殊关键词匹配" : nil
            )
        }
        let sessionsByWs: [String: [SessionInfo]] = [
            home.jid: [SessionInfo(id: "main", name: "主对话", createdAt: "2026-12-06T00:00:00Z")],
            project.jid: projectSessions,
            emptyWs.jid: [],
        ]

        // 1. Collapsed home + expanded project (paginated to 6) + expanded empty workspace
        let rows = HCWorkspaceDirectoryLayout.rows(
            workspaces: [home, project, emptyWs],
            sessionsByWorkspace: sessionsByWs,
            trimmedQuery: "",
            isLoadingSessions: false,
            isWorkspaceExpanded: { $0 != home.jid },
            visibleSessionLimit: { _ in 6 },
            initialSessionsPerWorkspace: 6
        )

        #expect(Set(rows.map(\.id)).count == rows.count)
        #expect(rows.map(\.id) == [
            "ws-header#web:home",
            "ws-header#web:oncall",
            "web:oncall#s-1",
            "web:oncall#s-2",
            "web:oncall#s-3",
            "web:oncall#s-4",
            "web:oncall#s-5",
            "web:oncall#s-6",
            "ws-more#web:oncall",
            "ws-header#web:empty",
            "ws-empty#web:empty",
        ])

        // Swipe scopes are strictly isolated per sibling row and directly drive HCDirectoryRowActionsModifier
        #expect(rows[0].swipeScope == .workspace(workspace: home, canDeleteAndPin: false))
        #expect(rows[1].swipeScope == .workspace(workspace: project, canDeleteAndPin: true))
        for (offset, sessionIdx) in (2...7).enumerated() {
            #expect(rows[sessionIdx].swipeScope == .session(workspace: project, session: projectSessions[offset]))
        }
        #expect(rows[8].swipeScope == .disabled)
        #expect(rows[9].swipeScope == .workspace(workspace: emptyWs, canDeleteAndPin: true))
        #expect(rows[10].swipeScope == .disabled)

        if case let .workspaceHeader(_, _, count, hasRunning, isExpanded, _) = rows[1].kind {
            #expect(count == 8)
            #expect(hasRunning == true)
            #expect(isExpanded == true)
        } else {
            Issue.record("Expected workspaceHeader row for web:oncall")
        }
        if case let .showMore(jid, remaining) = rows[8].kind {
            #expect(jid == project.jid)
            #expect(remaining == 2)
        } else {
            Issue.record("Expected showMore row for web:oncall")
        }

        // 2. Expanded beyond initial limit emits collapse row instead of showMore
        let fullyExpanded = HCWorkspaceDirectoryLayout.rows(
            workspaces: [project],
            sessionsByWorkspace: sessionsByWs,
            trimmedQuery: "",
            isLoadingSessions: false,
            isWorkspaceExpanded: { _ in true },
            visibleSessionLimit: { _ in 12 },
            initialSessionsPerWorkspace: 6
        )
        #expect(fullyExpanded.last?.id == "ws-collapse#web:oncall")
        #expect(fullyExpanded.last?.swipeScope == .disabled)

        // 3. Loading empty workspace emits loading row with .disabled swipeScope
        let loadingRows = HCWorkspaceDirectoryLayout.rows(
            workspaces: [emptyWs],
            sessionsByWorkspace: sessionsByWs,
            trimmedQuery: "",
            isLoadingSessions: true,
            isWorkspaceExpanded: { _ in true },
            visibleSessionLimit: { _ in 6 },
            initialSessionsPerWorkspace: 6
        )
        #expect(loadingRows.map(\.id) == ["ws-header#web:empty", "ws-loading#web:empty"])
        #expect(loadingRows[1].swipeScope == .disabled)

        // 4. Search auto-expands collapsed workspaces and bypasses pagination for matching previews
        let searchRows = HCWorkspaceDirectoryLayout.rows(
            workspaces: [project],
            sessionsByWorkspace: sessionsByWs,
            trimmedQuery: "特殊关键词",
            isLoadingSessions: false,
            isWorkspaceExpanded: { _ in false },
            visibleSessionLimit: { _ in 6 },
            initialSessionsPerWorkspace: 6
        )
        #expect(searchRows.map(\.id) == ["ws-header#web:oncall", "web:oncall#s-7"])
        #expect(searchRows[0].swipeScope == .workspace(workspace: project, canDeleteAndPin: true))
        #expect(searchRows[1].swipeScope == .session(workspace: project, session: projectSessions[6]))

        // Directory and feed hide delegated workers until the user searches for them.
        let worker = SessionInfo(id: "worker", name: "后台任务", createdAt: "", sourceKind: "work_item")
        let sessions = [project.jid: [worker]]
        #expect(HCWorkspaceDirectoryLayout.matchedSessions(
            in: project, sessionsByWorkspace: sessions, trimmedQuery: ""
        ).isEmpty)
        #expect(HCWorkspaceDirectoryLayout.matchedSessions(
            in: project, sessionsByWorkspace: sessions, trimmedQuery: "后台任务"
        ) == [worker])
    }

}

private actor DictationSleepGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var countWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    private var totalStarted = 0

    func wait() async {
        totalStarted += 1
        let ready = countWaiters.filter { totalStarted >= $0.0 }
        countWaiters.removeAll { totalStarted >= $0.0 }
        for (_, cont) in ready {
            cont.resume()
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func waitForCount(_ target: Int) async {
        if totalStarted >= target { return }
        await withCheckedContinuation { continuation in
            countWaiters.append((target, continuation))
        }
    }

    func resumeFirst() {
        guard !waiters.isEmpty else { return }
        waiters.removeFirst().resume()
    }

    func resumeAll() {
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
        let pendingCount = countWaiters
        countWaiters.removeAll()
        for (_, continuation) in pendingCount {
            continuation.resume()
        }
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
}

/// Holds an outbox attachment read open until the test releases it.
private final class OutboxReadGate: @unchecked Sendable {
    private let lock = NSLock()
    private let result: [OutgoingImageAttachment]
    private let reading = AsyncStream.makeStream(of: Void.self)
    private let released = AsyncStream.makeStream(of: Void.self)
    private var count = 0

    init(result: [OutgoingImageAttachment]) { self.result = result }

    var readCount: Int { lock.withLock { count } }

    func read() async -> [OutgoingImageAttachment] {
        lock.withLock { count += 1 }
        reading.continuation.yield(())
        for await _ in released.stream { break }
        return result
    }

    func waitUntilReading() async { for await _ in reading.stream { break } }
    func release() { released.continuation.yield(()) }
}
