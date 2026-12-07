import Foundation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

private final class FixCredentials: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}
private actor FixGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if released { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() { released = true; for waiter in waiters { waiter.resume() }; waiters = [] }
}
private final class FixProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) async -> (Int, String))?
    private var loadingTask: Task<Void, Never>?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let handler = Self.handler
        loadingTask = Task { @Sendable [self, request = request] in
            let (code, body) = await handler?(request) ?? (500, "{}")
            guard !Task.isCancelled else { return }
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8)); client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { loadingTask?.cancel() }
}

@MainActor
private final class FixBadge: PendingBadgeAuthorizing {
    let started = AsyncStream.makeStream(of: Void.self)
    let release = AsyncStream.makeStream(of: Void.self)
    func requestBadgePermission() async throws -> Bool {
        started.continuation.yield(())
        for await _ in release.stream { break }
        return true
    }
    func setCount(_ count: Int) async throws {}
}

@Suite("Review cancellation and race regressions", .serialized)
@MainActor
struct ReviewFixTests {
    func store() -> AppStore {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixProtocol.self]
        let defaults = UserDefaults(suiteName: "fix-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let store = AppStore(keychain: FixCredentials(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
                             urlSession: URLSession(configuration: configuration), stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("fix-\(UUID())"), autoRestore: false, enableWebSocket: false)
        store.activateIdentity(serverURL: "https://example.test", username: "alice")
        store.serverURLString = "https://example.test"
        store.currentUser = UserPublic(id: "alice", username: "alice", role: "member")
        store.connectionState = .connected(demo: false)
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: store.serverURLString)!, sessionToken: "token", session: store.urlSession, enableResponseCache: false)
        store.workspaces = [WorkspaceGroup(jid: "web:w", name: "项目", folder: "project")]
        store.sessionsByWorkspace["web:w"] = [SessionInfo(id: "s", name: "会话", status: "idle", createdAt: "")]
        store.selectedWorkspaceJid = "web:w"; store.selectedSessionId = "s"
        return store
    }

    @Test("Every busy category resets after cancellation", arguments: [
        "inbox", "messages", "workspaces", "older", "modelLoad", "modelUpdate", "effort", "defaultModel", "create", "upload", "files",
        "domain", "agents", "automations", "capabilities", "observability", "workflow", "management", "reviewSave", "reviewDelete", "reviewDirectory",
        "trace", "followUp", "send", "retryReply", "watch", "login", "toggleAutomation", "runAutomation"
    ])
    func cancelledBusyOperation(action: String) async throws {
        let store = store(), gate = FixGate(), started = AsyncStream.makeStream(of: Void.self)
        let key = try #require(store.activeSessionKey)
        let message = ChatMessage(id: "m", chatJid: key, sender: "alice", senderName: "我", content: "输入", timestamp: "2026-01-01T00:00:00Z", isFromMe: false, turnId: "turn")
        store.messagesBySessionKey[key] = [message]
        store.hasMoreMessagesBySessionKey[key] = true
        store.composerText = "发送草稿"
        let target = try #require(store.reviewTarget(path: "a.md"))
        FixProtocol.handler = { _ in
            started.continuation.yield(())
            await gate.wait()
            return (500, #"{"error":"test failure"}"#)
        }
        defer { FixProtocol.handler = nil; started.continuation.finish() }
        let operation = Task {
            switch action {
            case "inbox": await store.refreshInbox()
            case "messages": await store.selectSession(workspaceJid: "web:w", sessionId: "s")
            case "workspaces": await store.refreshWorkspaces()
            case "older": await store.loadOlderMessages()
            case "modelLoad": await store.loadActiveModelSelection(force: true)
            case "modelUpdate": _ = await store.selectModel(ModelOptionItem(model: "model", displayName: "模型"))
            case "effort": _ = await store.selectEffort("high")
            case "defaultModel": _ = await store.resetModelToDefault()
            case "create": _ = await store.createSession(in: "web:w")
            case "upload": await store.uploadFileToActiveWorkspace(fileName: "a.txt", data: Data([1]))
            case "files": await store.browseWorkspaceFiles(subpath: "docs")
            case "domain": await store.refreshPlatformOverview()
            case "agents": await store.loadAgentsIfNeeded(force: true)
            case "automations": await store.loadAutomationsAndWorkItemsIfNeeded(force: true)
            case "capabilities": await store.loadCapabilitiesIfNeeded(force: true)
            case "observability": await store.loadObservabilityIfNeeded(force: true)
            case "workflow": _ = await store.workflowRequest(key: "test", fetch: { try await store.apiClient!.fetchAgentProfiles() }, apply: { _ in Issue.record("Cancelled result applied") })
            case "management": _ = await store.managementValue(key: "test") { try await store.apiClient!.fetchAgentProfiles() }
            case "reviewSave": _ = await store.saveReviewText(target, original: "", draft: "draft")
            case "reviewDelete": _ = await store.deleteReviewFile(target)
            case "reviewDirectory": _ = await store.createReviewDirectory(target, name: "new")
            case "trace": await store.loadTurnTrace(for: message)
            case "followUp": _ = await store.actOnFollowUp(messageId: "queued", action: .cancel)
            case "send": _ = await store.sendCurrentDraft()
            case "retryReply": await store.retryInterruptedReply(ChatMessage(id: "reply", chatJid: key, sender: "bot", senderName: "bot", content: "中断", timestamp: "2026-01-02T00:00:00Z", isFromMe: true))
            case "watch": _ = await store.performWatchCommand(HCWatchCommand(identity: store.loginGeneration.uuidString, itemID: "missing", revision: "r", kind: .stop))
            case "login": await store.signIn(serverURL: store.serverURLString, username: "alice", password: "test")
            case "toggleAutomation": await store.toggleAutomation(AutomationItem(id: "a", name: "任务"))
            default: await store.runAutomationNow(AutomationItem(id: "a", name: "任务"))
            }
        }
        for await _ in started.stream { break }
        #expect(isBusy(store, action: action))
        operation.cancel()
        await gate.open()
        await operation.value
        #expect(!isBusy(store, action: action))
        #expect(store.busyRequests.isEmpty)
        #expect(store.sendingSessionKeys.isEmpty)
        #expect(store.pendingOutgoing.values.allSatisfy { !$0.isSending })
    }

    private func isBusy(_ store: AppStore, action: String) -> Bool {
        switch action {
        case "inbox": store.isRefreshingInbox
        case "messages": !store.loadingMessageKeys.isEmpty
        case "workspaces": store.isLoadingSessions
        case "older": store.isLoadingOlderMessages
        case "modelLoad": store.isLoadingModelSelection
        case "modelUpdate", "effort", "defaultModel": store.isUpdatingModelSelection
        case "create": store.isCreatingSession
        case "upload": store.isUploadingFile
        case "files": store.isLoadingFiles
        case "domain": store.isRefreshingDomain
        case "agents": store.isLoadingAgents
        case "automations": store.isLoadingAutomations
        case "capabilities": store.isLoadingCapabilities
        case "observability": store.isLoadingObservability
        case "trace": !store.turnTraceLoadingKeys.isEmpty
        case "followUp": !store.actingFollowUpIds.isEmpty
        case "send", "retryReply": !store.sendingSessionKeys.isEmpty
        case "watch": store.sharedData.watchCommandBusy
        case "login": store.isSwitchingServer
        default: !store.workflowBusyKeys.isEmpty
        }
    }

    @Test("Cancelling badge permission resets its busy state without applying a grant")
    func cancelBadgePermission() async {
        let store = store(), badge = FixBadge()
        store.badgeAuthorization = badge
        let request = Task { await store.setPendingBadgeEnabled(true) }
        for await _ in badge.started.stream { break }
        #expect(store.requestingBadgePermission)
        request.cancel(); badge.release.continuation.yield(())
        await request.value
        #expect(!store.requestingBadgePermission && !store.pendingBadgeEnabled)
    }

    @Test("Old generation and overlapping request completions cannot clear a newer busy lease")
    func busyLeaseOwnership() async {
        let store = store(), generation = store.loginGeneration
        let old = store.beginBusy(\.isLoadingCapabilities)
        let current = store.beginBusy(\.isLoadingCapabilities)
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            store.endBusy(\.isLoadingCapabilities, request: old, generation: generation)
        }
        await cancelled.value
        #expect(store.isLoadingCapabilities)
        store.retireIdentity(clearCredentials: false)
        let new = store.beginBusy(\.isLoadingCapabilities)
        store.endBusy(\.isLoadingCapabilities, request: current, generation: generation)
        #expect(store.isLoadingCapabilities)
        store.endBusy(\.isLoadingCapabilities, request: new, generation: store.loginGeneration)
        #expect(!store.isLoadingCapabilities)
    }

    @Test("A secondary window retires composer, attachments and selection in every window synchronously")
    func secondaryIdentityChange() {
        let owner = store(), first = owner.makeWindowStore(), second = owner.makeWindowStore()
        for window in [owner, first, second] {
            window.selectedWorkspaceJid = "web:w"; window.selectedSessionId = "s"
            window.composerText = "私有草稿"
            window.composerAttachments = [OutgoingImageAttachment(data: "aA==")]
            window.workflowBusyKeys = ["busy"]
        }
        first.retireIdentity(clearCredentials: false)
        for window in [owner, first, second] {
            #expect(window.selectedWorkspaceJid == nil && window.selectedSessionId == nil)
            #expect(window.composerText.isEmpty && window.composerAttachments.isEmpty)
            #expect(window.attachmentsBySessionKey.isEmpty && window.workflowBusyKeys.isEmpty)
        }
    }

    @Test("Echo acknowledges pending send before REST fails and preserves newer draft")
    func echoBeforeFailedResponse() async throws {
        let store = store(), gate = FixGate(), started = AsyncStream.makeStream(of: Void.self)
        store.composerText = "原草稿"
        FixProtocol.handler = { _ in started.continuation.yield(()); await gate.wait(); return (500, "{}") }
        defer { FixProtocol.handler = nil }
        let send = Task { await store.sendCurrentDraft() }
        for await _ in started.stream { break }
        let pending = try #require(store.pendingOutgoing.values.first)
        #expect(store.composerText == "原草稿")
        store.composerText = "新的草稿"
        store.handleSocketEvent(.newMessage(chatJid: pending.sessionKey, message: ChatMessage(id: "server", chatJid: pending.sessionKey, sender: "alice", senderName: "我", content: pending.content, timestamp: pending.timestamp, isFromMe: false, clientMessageId: pending.id)))
        #expect(store.pendingOutgoing.isEmpty)
        #expect(store.composerText == "新的草稿")
        await gate.open()
        #expect(await send.value)
        #expect(store.activeMessages.filter { $0.id == "server" }.count == 1)
    }

    @Test("Run start preserves earlier text and thinking deltas; older reply leaves active reducer intact")
    func runOrdering() throws {
        let store = store(), key = try #require(store.activeSessionKey)
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "先到文本")))
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "run"))
        #expect(store.reducerBySessionKey[key]?.partialText == "先到文本")
        store.handleSocketEvent(.agentReply(chatJid: key, text: "旧 run 的回复", runId: "old"))
        #expect(store.reducerBySessionKey[key]?.partialText == "先到文本")
        #expect(store.activeMessages.contains { $0.content == "旧 run 的回复" })
        store.handleSocketEvent(.streamEvent(chatJid: key, payload: StreamEventPayload(eventType: "text_delta", text: "新 run 提前增量", runId: "next")))
        store.handleSocketEvent(.runStarted(chatJid: key, runId: "next"))
        store.flushPendingStreamDeltas(for: key)
        #expect(store.reducerBySessionKey[key]?.partialText == "新 run 提前增量")
    }

    @Test("Complete slash commands send; partial commands keep completion candidates")
    func completeCommands() {
        let store = store()
        store.composerText = "/fresh"
        #expect(ComposerAutocompleteOverlay.choices(trigger: ComposerAutocompleteTrigger.detect(in: store.composerText), store: store).isEmpty)
        store.composerText = "/fre"
        #expect(ComposerAutocompleteOverlay.choices(trigger: ComposerAutocompleteTrigger.detect(in: store.composerText), store: store).first?.title == "/fresh")
    }

    @Test("Deep-link newSession opens confirmation without server mutation")
    func newSessionRoute() async {
        let store = store(), before = store.sessionsByWorkspace
        #expect(await store.performSystemRoute(.newTask(workspace: "web:w", prompt: "准备工作", newSession: true)))
        #expect(store.newSessionWorkspaceJid == "web:w")
        #expect(store.composerText == "准备工作")
        #expect(store.sessionsByWorkspace == before)
    }

    @Test("Background image export produces PNG and large editable content is refused")
    func exportAndSizeBound() async throws {
        let data = try await Task.detached { try ReplyImageEncoder.png(content: "# 回复\n\n你好\n\n```swift\nlet a = 1\n```", dark: true) }.value
        #expect(Array(data.prefix(8)) == [137, 80, 78, 71, 13, 10, 26, 10])
        let store = store(), target = try #require(store.reviewTarget(path: "a.md"))
        #expect(!(await store.saveReviewText(target, original: "", draft: String(repeating: "a", count: 512 * 1024 + 1))))
        #expect(store.domainErrors[target.id]?.contains("512 KB") == true)
    }
}

extension ReviewFixTests {
    @Test("Token rotations never reuse another token's in-flight registration")
    func rotatedAPNsTokens() async {
        let store = store(), gate = FixGate(), started = AsyncStream.makeStream(of: Void.self)
        FixProtocol.handler = { _ in started.continuation.yield(()); await gate.wait(); return (200, #"{"success":true}"#) }
        defer { FixProtocol.handler = nil }
        let first = Task { await store.syncAPNsTokenToServer("token-a") }
        for await _ in started.stream { break }
        let second = Task { await store.syncAPNsTokenToServer("token-b") }
        await Task.yield()
        #expect(store.sharedData.apnsRegistrationToken == "token-b")
        await gate.open()
        await first.value; await second.value
        #expect(store.registeredAPNsToken == "token-b")
        #expect(store.apnsRegistrationTask == nil)
    }

    @Test("Interrupted reply errors are bounded and retain the latest insertion")
    func boundedInterruptedErrors() {
        let store = store()
        for index in 0..<300 { store.interruptedReplyErrors[String(index)] = "failure" }
        #expect(store.interruptedReplyErrors.count == 128)
        #expect(store.interruptedReplyErrors["299"] == "failure")
        #expect(store.interruptedReplyErrors["0"] == nil)
    }

    @Test("Filtered memory never becomes the total; A to B to A ignores the wrong workspace TTL")
    func memoryMetadataAndTTL() async {
        let store = store()
        FixProtocol.handler = { _ in (200, #"{"items":[],"skills":[],"servers":[],"plugins":[],"automations":[]}"#) }
        defer { FixProtocol.handler = nil }
        await store.loadPlatformOverviewIfNeeded()
        #expect(store.loadedMemoryWorkspaceJid == "web:w")
        await store.refreshMemory(workspaceJid: "web:w", query: "过滤")
        #expect(store.loadedMemoryWorkspaceJid == nil)
        store.selectedWorkspaceJid = "web:b"
        await store.loadPlatformOverviewIfNeeded()
        #expect(store.loadedMemoryWorkspaceJid == "web:b")
        store.selectedWorkspaceJid = "web:w"
        await store.loadPlatformOverviewIfNeeded()
        #expect(store.loadedMemoryWorkspaceJid == "web:w")
    }
}

extension ReviewFixTests {
    @Test("Voice transcription cleanup ignores cancellation and preserves a newer recording")
    func voiceCleanupOwnership() async {
        let voice = ComposerVoiceDictation(), generation = voice.sessionGeneration
        voice.state = .transcribing
        let cleanup = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            voice.finishTranscription(generation: generation)
        }
        await cleanup.value
        #expect(voice.state == .idle)
        voice.cancel()
        voice.state = .recording
        voice.finishTranscription(generation: generation)
        #expect(voice.state == .recording)
        voice.cancel()
    }

    @Test("Slow file responses cannot replace the newer directory in another scene")
    func staleFilesAcrossWindows() async throws {
        let owner = store(), other = owner.makeWindowStore(), gate = FixGate(), started = AsyncStream.makeStream(of: Void.self)
        other.selectedWorkspaceJid = "web:w"; other.selectedSessionId = "s"
        FixProtocol.handler = { request in
            if request.url?.query?.contains("path=old") == true {
                started.continuation.yield(())
                await gate.wait()
                return (200, #"{"files":[{"name":"old.txt","path":"old/old.txt","type":"file"}]}"#)
            }
            return (200, #"{"files":[{"name":"new.txt","path":"new/new.txt","type":"file"}]}"#)
        }
        defer { FixProtocol.handler = nil }
        let old = Task { await owner.browseWorkspaceFiles(subpath: "old") }
        for await _ in started.stream { break }
        await other.browseWorkspaceFiles(subpath: "new")
        #expect(owner.filesByWorkspace["web:w"]?.first?.name == "new.txt")
        await gate.open(); await old.value
        #expect(owner.filesByWorkspace["web:w"]?.first?.name == "new.txt")
        #expect(!owner.isLoadingFiles && !other.isLoadingFiles)
    }
}

extension ReviewFixTests {
    @Test("Cancel authentication retires the restore client and cached data in every scene")
    func cancelRestoreClient() {
        let owner = store(), other = owner.makeWindowStore(), generation = owner.loginGeneration
        owner.connectionState = .authenticating
        owner.isAuthenticatingPasskey = true; other.isSwitchingServer = true
        owner.cancelAuthentication()
        #expect(owner.apiClient == nil && owner.currentUser == nil)
        #expect(owner.connectionState == .signedOut)
        #expect(owner.workspaces.isEmpty && owner.sessionsByWorkspace.isEmpty)
        #expect(owner.loginGeneration != generation)
        #expect(!owner.isAuthenticatingPasskey && !other.isSwitchingServer)
    }
}

extension ReviewFixTests {
    @Test("Members can stop their runs; failed watch commands release the revision and command ID")
    func watchPermissionsAndRetry() async throws {
        let store = store(), key = try #require(store.activeSessionKey)
        store.runnerStates[key] = "running"; store.activeRunIdBySessionKey[key] = "run"
        #expect(store.watchContent.items.contains { $0.actions.contains(.stop) })
        store.currentUser = UserPublic(id: "guest", username: "guest", role: "guest")
        #expect(store.watchContent.items.allSatisfy { $0.actions.isEmpty })
        store.currentUser = UserPublic(id: "alice", username: "alice", role: "member")
        store.runnerStates = [:]; store.activeRunIdBySessionKey = [:]
        var work = WorkItem(id: "work", title: "审批", status: "open"); work.stage = "approval"
        store.workItems = [work]
        let item = try #require(store.watchContent.items.first { $0.actions.contains(.approve) })
        let command = HCWatchCommand(identity: store.loginGeneration.uuidString, itemID: item.id, revision: item.revision, kind: .approve)
        FixProtocol.handler = { request in
            switch request.url!.path {
            case "/api/groups": return (200, #"{"groups":{},"sessions_by_group":{}}"#)
            case "/api/work-items": return (200, #"{"items":[{"id":"work","title":"审批","status":"open","stage":"approval"}]}"#)
            case "/api/work-items/work/approve": return (403, #"{"error":"稍后重试"}"#)
            default: return (200, "{}")
            }
        }
        defer { FixProtocol.handler = nil }
        for _ in 0..<2 {
            #expect(await store.performWatchCommand(command) == "稍后重试")
            #expect(!store.sharedData.handledWatchCommands.contains(command.id))
            #expect(!store.sharedData.consumedWatchItems.contains(command.itemID + "|" + command.revision))
            #expect(!store.sharedData.watchCommandBusy)
        }
    }

    // Regression: reopening a conversation jumped to neither the newest message nor the
    // position the user had scrolled to.
    @Test("Read anchors round-trip per session, drop on bottom-follow, and survive a cold start")
    func readAnchorsPersistPerSession() throws {
        let defaults = UserDefaults(suiteName: "anchor-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let make = {
            AppStore(
                keychain: FixCredentials(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
                urlSession: URLSession(configuration: .ephemeral),
                stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("anchor-\(UUID())"),
                autoRestore: false, enableWebSocket: false
            )
        }

        let store = make()
        store.rememberReadAnchor("m7", for: "web:w#agent:a")
        store.rememberReadAnchor("m3", for: "web:w#agent:b")
        #expect(store.lastReadAnchorBySessionKey["web:w#agent:a"]?.messageId == "m7")
        #expect(store.lastReadAnchorBySessionKey["web:w#agent:b"]?.messageId == "m3")

        // Scrolling back to the bottom clears the anchor so the next visit shows the newest message.
        store.rememberReadAnchor(nil, for: "web:w#agent:a")
        #expect(store.lastReadAnchorBySessionKey["web:w#agent:a"] == nil)
        #expect(store.lastReadAnchorBySessionKey["web:w#agent:b"]?.messageId == "m3")

        // Cold start: a brand-new store reads them back off disk.
        let relaunched = make()
        #expect(relaunched.lastReadAnchorBySessionKey["web:w#agent:b"]?.messageId == "m3")
        #expect(relaunched.lastReadAnchorBySessionKey["web:w#agent:a"] == nil)

        // Placement only honours an anchor whose message is still loaded.
        relaunched.messagesBySessionKey["web:w#agent:b"] = [
            ChatMessage(id: "m3", chatJid: "web:w#agent:b", sender: "alice", senderName: "我", content: "旧", timestamp: "2026-01-01T00:00:00Z", isFromMe: false)
        ]
        #expect(relaunched.initialScrollPlacement(for: "web:w#agent:b") == .anchor(messageId: "m3"))
        relaunched.messagesBySessionKey["web:w#agent:b"] = []
        #expect(relaunched.initialScrollPlacement(for: "web:w#agent:b") == .bottom)
        #expect(relaunched.initialScrollPlacement(for: "web:w#agent:never") == .bottom)
    }

    // Regression: the chat UI runs on a per-scene window store, which never loaded the anchors
    // persisted by the previous launch, so a cold start always landed on the newest message.
    @Test("Window stores read and write the same persisted read anchors as their owner")
    func readAnchorsAreSharedWithWindowStores() throws {
        let defaults = UserDefaults(suiteName: "anchor-window-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let make = {
            AppStore(
                keychain: FixCredentials(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
                urlSession: URLSession(configuration: .ephemeral),
                stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("anchor-window-\(UUID())"),
                autoRestore: false, enableWebSocket: false
            )
        }

        let firstLaunchWindow = make().makeWindowStore()
        firstLaunchWindow.rememberReadAnchor("m5", for: "web:w#agent:a")

        // Cold start: the scene's window store is what the chat view asks for a placement.
        let owner = make()
        let window = owner.makeWindowStore()
        #expect(window.lastReadAnchorBySessionKey["web:w#agent:a"]?.messageId == "m5")
        window.messagesBySessionKey["web:w#agent:a"] = [
            ChatMessage(id: "m5", chatJid: "web:w#agent:a", sender: "alice", senderName: "我", content: "旧", timestamp: "2026-01-01T00:00:00Z", isFromMe: false)
        ]
        #expect(window.initialScrollPlacement(for: "web:w#agent:a") == .anchor(messageId: "m5"))

        // A second window sees what the first one remembers.
        let otherWindow = owner.makeWindowStore()
        window.rememberReadAnchor("m9", for: "web:w#agent:b")
        #expect(otherWindow.lastReadAnchorBySessionKey["web:w#agent:b"]?.messageId == "m9")
        #expect(owner.lastReadAnchorBySessionKey["web:w#agent:b"]?.messageId == "m9")
    }

    @Test("Opening a session asks for a placement, not a scroll to the bottom, and keeps its anchor")
    func selectingSessionRequestsPlacementNotBottom() async throws {
        let defaults = UserDefaults(suiteName: "anchor-placement-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let store = AppStore(
            keychain: FixCredentials(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: URLSession(configuration: .ephemeral),
            stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("anchor-placement-\(UUID())"),
            autoRestore: false, enableWebSocket: false
        )
        store.enterDemoMode()
        let ws = try #require(store.workspaces.first)
        let session = try #require(store.sessionsByWorkspace[ws.jid]?.first)
        let key = "\(ws.jid)#agent:\(session.id)"
        await store.selectSession(workspaceJid: ws.jid, sessionId: session.id)
        let anchorId = try #require(store.activeMessages.first?.id)
        store.rememberReadAnchor(anchorId, for: key)

        let bottomBefore = store.scrollToBottomTrigger
        let placementBefore = store.contentPlacementTrigger
        await store.selectSession(workspaceJid: ws.jid, sessionId: session.id)

        #expect(store.contentPlacementTrigger != placementBefore)
        #expect(store.scrollToBottomTrigger == bottomBefore)
        #expect(store.initialScrollPlacement(for: key) == .anchor(messageId: anchorId))

        // Sending is the one thing that still jumps to the newest message.
        store.composerText = "新消息"
        await store.sendCurrentDraft()
        #expect(store.scrollToBottomTrigger != bottomBefore)
    }

    @Test("Remembered anchors are capped so the store cannot grow without bound")
    func readAnchorsAreTrimmed() {
        let defaults = UserDefaults(suiteName: "anchor-trim-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let store = AppStore(
            keychain: FixCredentials(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: URLSession(configuration: .ephemeral),
            stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("anchor-trim-\(UUID())"),
            autoRestore: false, enableWebSocket: false
        )
        let limit = AppStore.lastReadAnchorsLimit
        let base = Date(timeIntervalSince1970: 1_000_000)
        for index in 0..<(limit + 25) {
            store.rememberReadAnchor("m\(index)", for: "web:w#agent:\(index)", now: base.addingTimeInterval(Double(index)))
        }
        #expect(store.lastReadAnchorBySessionKey.count == limit)
        // The oldest writes are the ones evicted; the newest survive.
        #expect(store.lastReadAnchorBySessionKey["web:w#agent:0"] == nil)
        #expect(store.lastReadAnchorBySessionKey["web:w#agent:\(limit + 24)"]?.messageId == "m\(limit + 24)")
    }

    @Test("Re-remembering the same anchor refreshes its eviction time, at most hourly")
    func sameAnchorRefreshesEvictionTime() {
        let defaults = UserDefaults(suiteName: "anchor-refresh-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let store = AppStore(
            keychain: FixCredentials(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: URLSession(configuration: .ephemeral),
            stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("anchor-refresh-\(UUID())"),
            autoRestore: false, enableWebSocket: false
        )
        let key = "web:w#agent:a"
        let base = Date(timeIntervalSince1970: 1_000_000)
        store.rememberReadAnchor("m1", for: key, now: base)
        store.rememberReadAnchor("m1", for: key, now: base.addingTimeInterval(60))
        #expect(store.lastReadAnchorBySessionKey[key]?.updatedAt == base)
        let later = base.addingTimeInterval(AppStore.readAnchorRefreshInterval)
        store.rememberReadAnchor("m1", for: key, now: later)
        #expect(store.lastReadAnchorBySessionKey[key]?.updatedAt == later)
        #expect(store.lastReadAnchorBySessionKey[key]?.messageId == "m1")
    }

    @Test("Bottom settle tracker and repin budget handle LazyVStack growth and expose measuredContentHeight")
    func bottomSettleAndRepinBudgetWithRowTracker() {
        let trackerBox = ChatVisibleRowTracker()
        #expect(trackerBox.measuredContentHeight == nil)
        trackerBox.setViewport(top: 40_000, bottom: 40_767, contentHeight: 40_767.4)
        #expect(trackerBox.measuredContentHeight == 40_767)
        #expect((trackerBox.distanceFromBottom ?? 99) < 1)
        #expect(trackerBox.viewportOverlapsContent == true)

        let strandedTracker = ChatVisibleRowTracker()
        strandedTracker.setViewport(top: 41_000, bottom: 41_700, contentHeight: 40_767)
        #expect(strandedTracker.viewportOverlapsContent == false)
        strandedTracker.setViewport(top: 100, bottom: 100, contentHeight: 40_767)
        #expect(strandedTracker.viewportOverlapsContent == nil)

        var settle = HCChatScrollPolicy.BottomSettleTracker(requiredStableTicks: 2)
        func step(tailOnScreen: Bool) -> HCChatScrollPolicy.BottomSettleAction {
            settle.record(
                distanceFromBottom: trackerBox.distanceFromBottom,
                contentHeight: trackerBox.measuredContentHeight,
                tailOnScreen: tailOnScreen
            )
        }
        #expect(step(tailOnScreen: true) == .waitForStability)
        // Late LazyVStack expansion of tail row pushes distance > 80pt: must scroll again.
        trackerBox.setViewport(top: 40_000, bottom: 40_767, contentHeight: 40_950)
        #expect(step(tailOnScreen: true) == .scrollAgain)
        // Re-landing at bottom with unchanged contentHeight settles after two ticks.
        trackerBox.setViewport(top: 40_183, bottom: 40_950, contentHeight: 40_950)
        #expect(step(tailOnScreen: true) == .waitForStability)
        #expect(step(tailOnScreen: true) == .settled)

        // Post-settle height expansion uses bounded repin budget without infinite loops.
        var budget = HCChatScrollPolicy.BottomRepinBudget(maxAttemptsPerHeight: 2, maxConsecutiveAttempts: 4)
        func allow(_ height: Int) -> Bool { budget.consumeIfAllowed(contentHeight: height) }
        #expect(allow(40_950))
        #expect(allow(40_950))
        #expect(!allow(40_950))
        #expect(allow(41_120))
        budget.reset()
        #expect(allow(41_120))
    }

    @Test("ChatVisibleRowTracker.isAnchorAligned distinguishes peeking/drifted rows from top-aligned anchors")
    func anchorAlignedAndRestoreTrackerIntegration() {
        let tracker = ChatVisibleRowTracker()
        var restore = HCChatScrollPolicy.AnchorRestoreTracker(requiredStableTicks: 2)

        // Before viewport/extent are measured, a visibility flag alone cannot vouch for alignment.
        tracker.setVisible("m392", true)
        #expect(tracker.isOnScreen("m392"))
        #expect(!tracker.isAnchorAligned("m392"))

        // iPad-sized viewport (1000pt tall) showing rows 359..371 after LazyVStack expanded above m392.
        tracker.setViewport(top: 30_000, bottom: 31_000, contentHeight: 42_000)
        tracker.setVisible("m392", false)
        tracker.setVisible("m365", true)
        tracker.setExtent("m365", minY: 30_100, maxY: 30_300)
        #expect(
            restore.record(
                isAnchorOnScreen: tracker.isOnScreen("m392"),
                isAnchorAligned: tracker.isAnchorAligned("m392"),
                hasVisibleRows: tracker.hasVisibleRows,
                viewportOverlapsContent: tracker.viewportOverlapsContent,
                contentHeight: tracker.measuredContentHeight,
                canRetry: true
            ) == .retryCenter
        )

        // Center nudge materializes m392 in the lower half -> tracker forces .retryTop next.
        tracker.setVisible("m392", true)
        tracker.setViewport(top: 39_600, bottom: 40_600, contentHeight: 42_500)
        tracker.setExtent("m392", minY: 40_120, maxY: 40_340)
        #expect(tracker.isOnScreen("m392"))
        #expect(!tracker.isAnchorAligned("m392"))
        #expect(
            restore.record(
                isAnchorOnScreen: tracker.isOnScreen("m392"),
                isAnchorAligned: tracker.isAnchorAligned("m392"),
                hasVisibleRows: tracker.hasVisibleRows,
                viewportOverlapsContent: tracker.viewportOverlapsContent,
                contentHeight: tracker.measuredContentHeight,
                canRetry: true
            ) == .retryTop
        )

        // Row peeks at bottom edge -> still not aligned -> retries .top.
        tracker.setExtent("m392", minY: 40_550, maxY: 40_770)
        #expect(tracker.isOnScreen("m392"))
        #expect(!tracker.isAnchorAligned("m392"))
        #expect(
            restore.record(
                isAnchorOnScreen: tracker.isOnScreen("m392"),
                isAnchorAligned: tracker.isAnchorAligned("m392"),
                hasVisibleRows: tracker.hasVisibleRows,
                viewportOverlapsContent: tracker.viewportOverlapsContent,
                contentHeight: tracker.measuredContentHeight,
                canRetry: true
            ) == .retryTop
        )

        // Snapped cleanly to top of viewport and holds steady across 2 consecutive ticks at same height.
        tracker.setViewport(top: 40_540, bottom: 41_540, contentHeight: 43_000)
        tracker.setExtent("m392", minY: 40_540, maxY: 40_760)
        #expect(tracker.isAnchorAligned("m392"))
        #expect(
            restore.record(
                isAnchorOnScreen: tracker.isOnScreen("m392"),
                isAnchorAligned: tracker.isAnchorAligned("m392"),
                hasVisibleRows: tracker.hasVisibleRows,
                viewportOverlapsContent: tracker.viewportOverlapsContent,
                contentHeight: tracker.measuredContentHeight,
                canRetry: true
            ) == .waitForStability
        )
        #expect(
            restore.record(
                isAnchorOnScreen: tracker.isOnScreen("m392"),
                isAnchorAligned: tracker.isAnchorAligned("m392"),
                hasVisibleRows: tracker.hasVisibleRows,
                viewportOverlapsContent: tracker.viewportOverlapsContent,
                contentHeight: tracker.measuredContentHeight,
                canRetry: true
            ) == .landed
        )

        // Bottom-clamped row in the lower half is also accepted when the list cannot scroll any further down.
        tracker.setViewport(top: 42_000, bottom: 43_000, contentHeight: 43_000)
        tracker.setExtent("m392", minY: 42_700, maxY: 42_920)
        #expect(tracker.isAnchorAligned("m392"))
    }

    @Test("Back-to-back repin tasks never let a cancelled first task clear the second task handle")
    func backToBackRepinStaleDeferCannotClearNewTask() async {
        let activity = HCScrollActivity()
        let firstStarted = AsyncStream.makeStream(of: Void.self)
        let secondStarted = AsyncStream.makeStream(of: Void.self)
        let secondCancelled = AsyncStream.makeStream(of: Bool.self)

        let token1 = activity.beginRepin()
        let task1 = Task { @MainActor in
            defer { activity.finishRepin(token: token1) }
            firstStarted.continuation.yield(())
            try? await Task.sleep(for: .seconds(5))
        }
        activity.attachRepinTask(task1, for: token1)
        for await _ in firstStarted.stream { break }

        // Start a second repin before the first task's cancellation defer runs.
        let token2 = activity.beginRepin()
        let task2 = Task { @MainActor in
            defer { activity.finishRepin(token: token2) }
            secondStarted.continuation.yield(())
            do {
                try await Task.sleep(for: .seconds(5))
                secondCancelled.continuation.yield(false)
            } catch {
                secondCancelled.continuation.yield(Task.isCancelled)
            }
        }
        activity.attachRepinTask(task2, for: token2)

        // Wait until task1 finishes unwinding its stale defer AND task2 is active.
        await task1.value
        for await _ in secondStarted.stream { break }

        // Task1's stale defer must NOT have cleared task2's handle.
        #expect(activity.isCurrentRepin(token2))
        #expect(!activity.isCurrentRepin(token1))
        #expect(activity.repinTask != nil)

        // Cancelling now must genuinely cancel task2 and clear the reference.
        activity.cancelRepin()
        #expect(activity.repinTask == nil)
        var observedCancelled = false
        for await cancelled in secondCancelled.stream {
            observedCancelled = cancelled
            break
        }
        await task2.value
        #expect(observedCancelled)
    }

    @Test("openSessionSelection switches session, draft, and attachments atomically before any await")
    func openSessionSelectionIsAtomicForDraftsAndAttachments() async {
        let store = store()
        FixProtocol.handler = { _ in (200, #"{"messages":[],"hasMore":false,"followUps":[]}"#) }
        defer { FixProtocol.handler = nil }
        let sessionB = SessionInfo(id: "s2", name: "Session B", status: "idle", createdAt: "")
        store.sessionsByWorkspace["web:w"]?.append(sessionB)
        let keyA = SessionAddress.runtimeJid(workspaceJid: "web:w", sessionId: "s")
        let keyB = SessionAddress.runtimeJid(workspaceJid: "web:w", sessionId: "s2")
        let attachmentA = OutgoingImageAttachment(data: "AQ==", mimeType: "image/png", fileName: "a.png")
        let attachmentB = OutgoingImageAttachment(data: "Ag==", mimeType: "image/png", fileName: "b.png")

        store.composerText = "Draft for A"
        store.composerAttachments = [attachmentA]
        store.attachmentsBySessionKey[keyA] = [attachmentA]
        store.attachmentsBySessionKey[keyB] = [attachmentB]

        // Switch to B synchronously — BEFORE awaiting the returned task, selection + draft + attachments
        // must already reflect B, and an immediate composer edit must belong strictly to B, never A.
        let taskToB = store.openSessionSelection(workspaceJid: "web:w", sessionId: "s2", switchToChat: false)
        #expect(store.activeSessionKey == keyB)
        #expect(store.composerText == "")
        #expect(store.composerAttachments.map(\.fileName) == ["b.png"])

        store.composerText = "Draft for B"
        await taskToB.value

        #expect(store.draftText(for: "web:w", sessionId: "s") == "Draft for A")
        #expect(store.draftText(for: "web:w", sessionId: "s2") == "Draft for B")
        #expect(store.attachmentsBySessionKey[keyA]?.map(\.fileName) == ["a.png"])
        #expect(store.attachmentsBySessionKey[keyB]?.map(\.fileName) == ["b.png"])

        // Switching back to A synchronously restores A's draft and attachments on the same turn.
        let taskToA = store.openSessionSelection(workspaceJid: "web:w", sessionId: "s", switchToChat: false)
        #expect(store.activeSessionKey == keyA)
        #expect(store.composerText == "Draft for A")
        #expect(store.composerAttachments.map(\.fileName) == ["a.png"])
        await taskToA.value
    }
}

extension ReviewFixTests {
    @Test("Reopening a directory shows its last listing immediately while refreshing; failures drop it")
    func fileListingIsStaleWhileRevalidate() async throws {
        let store = store(), gate = FixGate(), started = AsyncStream.makeStream(of: Void.self)
        FixProtocol.handler = { _ in (200, #"{"files":[{"name":"a.md","path":"a.md","type":"file"}]}"#) }
        defer { FixProtocol.handler = nil }
        await store.browseWorkspaceFiles(subpath: "")
        #expect(store.activeFiles.map(\.name) == ["a.md"])

        // 换到别的目录再回来：网络还没返回时就能看到上次的列表，而不是空白加转圈。
        await store.browseWorkspaceFiles(subpath: "docs")
        FixProtocol.handler = { _ in
            started.continuation.yield(())
            await gate.wait()
            return (200, #"{"files":[{"name":"b.md","path":"b.md","type":"file"}]}"#)
        }
        let refresh = Task { await store.browseWorkspaceFiles(subpath: "") }
        for await _ in started.stream { break }
        #expect(store.activeFiles.map(\.name) == ["a.md"])
        #expect(store.isLoadingFiles)
        await gate.open(); await refresh.value
        #expect(store.activeFiles.map(\.name) == ["b.md"])
        #expect(!store.isLoadingFiles)

        // 缓存按会话区分：另一个会话（可能是独立 worktree）不会看到这份列表。
        store.sessionsByWorkspace["web:w"]?.append(SessionInfo(id: "t", name: "另一个", status: "idle", createdAt: ""))
        store.selectedSessionId = "t"
        FixProtocol.handler = { _ in (403, #"{"error":"无权限"}"#) }
        await store.browseWorkspaceFiles(subpath: "")
        #expect(store.activeFiles.isEmpty)

        // 读取失败后不再展示缓存的旧列表。
        store.selectedSessionId = "s"
        await store.browseWorkspaceFiles(subpath: "")
        #expect(store.activeFiles.isEmpty)
        #expect(store.chatError?.contains("无权限") == true)
    }
}
