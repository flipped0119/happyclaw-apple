import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import Testing

private final class StagingTestCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerCredentials?

    init(_ initial: ServerCredentials? = nil) {
        self.stored = initial
    }

    func save(_ credentials: ServerCredentials) throws {
        lock.withLock { stored = credentials }
    }

    func load() -> ServerCredentials? {
        lock.withLock { stored }
    }

    func clear() {
        lock.withLock { stored = nil }
    }
}

private actor StagingTestGate {
    private var arrived = 0
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []
    private var released = false
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func arriveAndWait() async {
        arrived += 1
        let waiters = arrivalWaiters
        arrivalWaiters.removeAll()
        waiters.forEach { $0.resume() }
        if released { return }
        await withCheckedContinuation { releaseWaiters.append($0) }
    }

    func waitForArrival(count: Int = 1) async {
        while arrived < count {
            await withCheckedContinuation { arrivalWaiters.append($0) }
        }
    }

    func release() {
        released = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private func stagingJSONResponse(url: URL, status: Int = 200, body: String) -> (HTTPURLResponse, Data) {
    let resp = HTTPURLResponse(
        url: url,
        statusCode: status,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "application/json"]
    )!
    return (resp, Data(body.utf8))
}

private func stagingReadBody(_ req: URLRequest) -> Data {
    if let body = req.httpBody { return body }
    guard let stream = req.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var bytes = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
        let count = stream.read(&buffer, maxLength: buffer.count)
        if count <= 0 { break }
        bytes.append(contentsOf: buffer.prefix(count))
    }
    return bytes
}

@Suite("ComposerSendStaging", .timeLimit(.minutes(1)))
@MainActor
struct ComposerSendStagingTests {
    private let transport = StubHTTPTransport()

    private struct Harness {
        let env: AppEnvironment
        let store: AppStore
        let scene: SceneSession
        let defaults: UserDefaults
        let suite: String
        let rootDir: URL
        let cloud: InMemoryKeyValueCloudStore
    }

    private func withHarness(
        cloud: InMemoryKeyValueCloudStore = InMemoryKeyValueCloudStore(),
        iCloudSyncEnabled: Bool = false,
        isNetworkSatisfied: (@MainActor () -> Bool)? = { true },
        now: (@Sendable () -> Date)? = nil,
        selectInitialSession: Bool = true,
        _ body: @MainActor (Harness) async throws -> Void
    ) async throws {
        let suite = "io.happyclaw.staging.tests.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(iCloudSyncEnabled, forKey: AppStore.iCloudSyncEnabledKey)
        let rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-staging-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)

        let url = try #require(URL(string: "https://staging.example.com"))
        let creds = ServerCredentials(serverURL: url.absoluteString, username: "alice", sessionToken: "tok.sig")
        let env = AppEnvironment(
            keychain: StagingTestCredentialStore(creds),
            userDefaults: defaults,
            cloudStore: cloud,
            httpTransport: transport,
            stateCacheDirectory: rootDir,
            outboxRetryDelays: [],
            isNetworkSatisfied: isNetworkSatisfied,
            now: now ?? Date.init,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: url.absoluteString,
            username: creds.username
        )
        let store = session.store
        store.serverURLString = url.absoluteString
        store.activateIdentity(serverURL: url.absoluteString, username: creds.username)
        store.apiClient = store.makeAPIClient(baseURL: url, sessionToken: creds.sessionToken)
        store.connectionState = .connected(demo: false)
        store.workspaces = [WorkspaceGroup(jid: "web:ios", name: "Home", folder: "main", isHome: true, isMyHome: true)]
        store.sessionsByWorkspace["web:ios"] = [
            SessionInfo(id: "s1", name: "主对话", status: "idle", createdAt: "2026-12-06T01:00:00Z"),
            SessionInfo(id: "s2", name: "次对话", status: "idle", createdAt: "2026-12-06T01:01:00Z"),
        ]
        let scene = env.makeSceneSession()
        if selectInitialSession {
            await scene.selectSession(workspaceJid: "web:ios", sessionId: "s1", loadContent: false)
        }
        defer {
            store.cancelAllOutboxTasks()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: rootDir)
        }
        try await body(Harness(env: env, store: store, scene: scene, defaults: defaults, suite: suite, rootDir: rootDir, cloud: cloud))
    }

    @Test("Outbox persist immediately clears text, attachments, pasted blocks, quote, and local draft across slow, timeout, offline, and HTTP failure sends")
    func outboxPersistClearsComposerAcrossSlowOfflineAndFailedSends() async throws {
        let networkOnline = LockedBox<Bool>(true)
        try await withHarness(isNetworkSatisfied: { networkOnline.value }) { h in
            let key = try #require(h.scene.activeSessionKey)
            let sibling = h.env.makeSceneSession()
            await sibling.selectSession(workspaceJid: "web:ios", sessionId: "s1", loadContent: false)

            // 1. Slow in-flight send: composer & sibling scene & local draft clear BEFORE HTTP returns.
            let gate = StagingTestGate()
            transport.responseHandler = { req in
                await gate.arriveAndWait()
                throw URLError(.timedOut)
            }
            let quote = ChatMessage(
                id: "q-1", chatJid: key, sender: "assistant", senderName: "HappyClaw",
                content: "原回复", timestamp: "2026-12-06T01:00:00Z", isFromMe: true
            )
            let photo = OutgoingImageAttachment(id: "att-1", data: "QUFB", mimeType: "image/png", fileName: "a.png")
            let block = HCPastedTextBlock(text: String(repeating: "p", count: 4_100))
            h.scene.composerText = "慢网测试正文"
            h.scene.composerAttachments = [photo]
            h.scene.composerPastedBlocks = [block]
            h.scene.replyingToMessage = quote
            sibling.composerText = "慢网测试正文"
            sibling.replyingToMessage = quote
            h.store.saveLocalDrafts()

            let slowTask = Task { await h.scene.sendCurrentDraft() }
            await gate.waitForArrival()

            #expect(h.scene.composerText.isEmpty)
            #expect(h.scene.composerAttachments.isEmpty)
            #expect(h.scene.composerPastedBlocks.isEmpty)
            #expect(h.scene.replyingToMessage == nil)
            #expect(sibling.composerText.isEmpty)
            #expect(sibling.replyingToMessage == nil)
            #expect(h.store.draftsBySessionKey[h.store.draftKey(key)] == nil)
            #expect(AppStore.loadLocalDrafts(from: h.defaults)[h.store.draftKey(key)] == nil)

            await gate.release()
            #expect(await slowTask.value == false)
            #expect(h.store.pendingOutgoing.count == 1)
            #expect(h.scene.composerText.isEmpty)

            // Clean up timeout entry before testing offline & HTTP 4xx/5xx directly.
            for id in Array(h.store.pendingOutgoing.keys) { h.store.discardPendingMessage(id) }

            // 2. Offline queue: composer clears on outbox persist immediately.
            networkOnline.value = false
            h.scene.composerText = "离线发送正文"
            h.scene.composerPastedBlocks = [HCPastedTextBlock(text: "离线大粘贴块")]
            h.scene.replyingToMessage = quote
            #expect(await h.scene.sendCurrentDraft() == false)
            #expect(h.scene.composerText.isEmpty)
            #expect(h.scene.composerPastedBlocks.isEmpty)
            #expect(h.scene.replyingToMessage == nil)
            #expect(h.store.pendingOutgoing.count == 1)
            for id in Array(h.store.pendingOutgoing.keys) { h.store.discardPendingMessage(id) }

            // 3. HTTP 400 & 500 failures: composer clears on outbox persist; pending bubble owns retry/edit.
            networkOnline.value = true
            for status in [400, 500] {
                transport.responseHandler = { req in
                    stagingJSONResponse(url: req.url!, status: status, body: #"{"error":"server rejected"}"#)
                }
                h.scene.composerText = "错误码 \(status)"
                h.scene.composerAttachments = [OutgoingImageAttachment(id: "att-\(status)", data: "QkJC")]
                h.scene.replyingToMessage = quote
                #expect(await h.scene.sendCurrentDraft() == false)
                #expect(h.scene.composerText.isEmpty)
                #expect(h.scene.composerAttachments.isEmpty)
                #expect(h.scene.replyingToMessage == nil)
                #expect(h.store.pendingOutgoing.count == 1)
                for id in Array(h.store.pendingOutgoing.keys) { h.store.discardPendingMessage(id) }
            }
        }
    }

    @Test("Outbox disk write failure and 50-item cap preserve composer text, pasted chips, attachments, quote, and local draft")
    func stagingFailureAndOutboxLimitPreserveComposerState() async throws {
        try await withHarness { h in
            let key = try #require(h.scene.activeSessionKey)
            let dir = try #require(h.store.outboxDirectory)
            let quote = ChatMessage(
                id: "q-keep", chatJid: key, sender: "assistant", senderName: "HappyClaw",
                content: "保留引用", timestamp: "2026-12-06T01:00:00Z", isFromMe: true
            )
            let photo = OutgoingImageAttachment(id: "att-keep", data: "QUFB")
            let chip = HCPastedTextBlock(text: String(repeating: "x", count: 3_500))

            // 1. Outbox disk write failure: block manifest file by placing a directory at `outbox.json`.
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("outbox.json"), withIntermediateDirectories: true)
            h.scene.composerText = "写盘失败保留"
            h.scene.composerPastedBlocks = [chip]
            h.scene.composerAttachments = [photo]
            h.scene.replyingToMessage = quote
            h.store.saveLocalDrafts()

            #expect(await h.scene.sendCurrentDraft() == false)
            #expect(h.scene.composerText == "写盘失败保留")
            #expect(h.scene.composerPastedBlocks == [chip])
            #expect(h.scene.composerAttachments == [photo])
            #expect(h.scene.replyingToMessage?.id == "q-keep")
            #expect(h.store.draftsBySessionKey[h.store.draftKey(key)]?.text == "写盘失败保留")
            #expect(h.store.pendingOutgoing.isEmpty)

            // Restore writable outbox directory.
            try FileManager.default.removeItem(at: dir.appendingPathComponent("outbox.json"))

            // 2. Outbox at 50-item cap: sending fails closed and preserves all composer state.
            for idx in 0 ..< HCMessageOutboxStore.maxEntriesPerIdentity {
                let id = "cap-\(idx)"
                h.store.pendingOutgoing[id] = PendingOutgoingMessage(
                    id: id, sessionKey: "web:ios#agent:s2", content: id,
                    attachments: [], mode: .queue, timestamp: "2026-12-06T00:00:00Z", isSending: false
                )
            }
            #expect(await h.scene.sendCurrentDraft() == false)
            #expect(h.scene.composerText == "写盘失败保留")
            #expect(h.scene.composerPastedBlocks == [chip])
            #expect(h.scene.composerAttachments == [photo])
            #expect(h.scene.replyingToMessage?.id == "q-keep")
            #expect(h.store.pendingOutgoing.count == HCMessageOutboxStore.maxEntriesPerIdentity)
        }
    }

    @Test("Mid-flight edits survive old ACK, consecutive sends queue without deadlock, and Edit restores text, attachments, and quote")
    func midFlightNewDraftSurvivesServerAckAndConsecutiveQueuedSendAvoidsDeadlock() async throws {
        try await withHarness { h in
            let key = try #require(h.scene.activeSessionKey)

            // 1. Mid-flight edit survives server ACK for the earlier message.
            let gate = StagingTestGate()
            transport.responseHandler = { req in
                await gate.arriveAndWait()
                return stagingJSONResponse(url: req.url!, body: #"{"success":true,"message_id":"srv-1","disposition":"started"}"#)
            }
            h.scene.composerText = "第一条慢消息"
            let firstTask = Task { await h.scene.sendCurrentDraft() }
            await gate.waitForArrival()
            #expect(h.scene.composerText.isEmpty)

            // User starts typing a new draft while the first message is still in-flight.
            h.scene.composerText = "正在编辑的新草稿"
            h.store.saveLocalDrafts()

            await gate.release()
            #expect(await firstTask.value)
            #expect(h.store.pendingOutgoing.isEmpty)
            #expect(h.scene.composerText == "正在编辑的新草稿")
            #expect(h.store.draftsBySessionKey[h.store.draftKey(key)]?.text == "正在编辑的新草稿")

            // 2. Failed message #1 in outbox -> sending message #2 (even identical text) queues directly without deadlock.
            transport.responseHandler = { req in
                stagingJSONResponse(url: req.url!, status: 500, body: #"{"error":"upstream down"}"#)
            }
            let quote = ChatMessage(
                id: "q-edit", chatJid: key, sender: "assistant", senderName: "HappyClaw",
                content: "失败引用原文", timestamp: "2026-12-06T01:00:00Z", isFromMe: true
            )
            let photo = OutgoingImageAttachment(id: "att-edit", data: "Q0ND", mimeType: "image/png", fileName: "e.png")
            h.scene.composerText = "重复也可排队"
            h.scene.composerAttachments = [photo]
            h.scene.replyingToMessage = quote
            #expect(await h.scene.sendCurrentDraft() == false)
            let firstFailed = try #require(h.store.pendingOutgoing.values.first)
            #expect(h.scene.composerText.isEmpty)

            // Immediately send a second message with identical text — must queue behind firstFailed, never deadlock.
            h.scene.composerText = "重复也可排队"
            #expect(await h.scene.sendCurrentDraft() == false)
            #expect(h.store.pendingOutgoing.count == 2)
            #expect(h.scene.composerText.isEmpty)
            let secondQueued = try #require(h.store.pendingOutgoing.values.first { $0.id != firstFailed.id })
            #expect(secondQueued.isWaitingAutoRetry)
            #expect(h.store.isPendingBlockedByFailedHead(secondQueued))

            // 3. Clicking Edit on the failed message restores text, attachment, and quote cleanly.
            h.store.discardPendingMessage(secondQueued.id)
            h.scene.editPendingMessage(firstFailed.id)
            #expect(h.store.pendingOutgoing.isEmpty)
            #expect(h.scene.composerText == "重复也可排队")
            #expect(h.scene.composerAttachments == [photo])
            #expect(h.scene.replyingToMessage?.id == "q-edit")
        }
    }

    @Test("Over-4000-char local drafts survive reload and delete cleanly without zombie resurrection; cloud KVS caps stay intact and same-ms rewrites survive tombstones")
    func longLocalDraftOver4000CharsSurvivesReloadAndDeletesCleanlyWithCloudAndSameMsRewrite() async throws {
        let clock = LockedBox<Date>(Date(timeIntervalSince1970: 1_800_000_000))
        let cloud = InMemoryKeyValueCloudStore()
        try await withHarness(cloud: cloud, iCloudSyncEnabled: true, now: { clock.value }) { h in
            let key = try #require(h.scene.activeSessionKey)
            let scopedKey = h.store.draftKey(key)
            let longDraft = String(repeating: "文", count: 5_500)

            // Seed >20 local drafts across sessions plus a 5,500-char draft in the active session.
            for idx in 0 ..< 22 {
                let otherKey = h.store.draftKey("web:ios#agent:extra-\(idx)")
                h.store.draftsBySessionKey[otherKey] = SyncedDraft(
                    text: "extra-\(idx)",
                    updatedAt: clock.value.timeIntervalSince1970 - Double(50 - idx)
                )
            }
            h.scene.composerText = longDraft
            h.store.saveLocalDrafts()
            h.store.pushCloudSnapshotIfEnabled()

            // Local persistence preserves full 5,500 chars and all 23 drafts.
            let reloadedLocal = AppStore.loadLocalDrafts(from: h.defaults)
            #expect(reloadedLocal[scopedKey]?.text == longDraft)
            #expect(reloadedLocal.count == 23)

            // Cloud KVS snapshot enforces 4,000-char & 20-draft caps.
            let remoteSnapshot = try #require(CloudSyncEngine(store: cloud).loadRemoteSnapshot())
            #expect(remoteSnapshot.drafts.count == CloudSyncEngine.maxDrafts)
            #expect(remoteSnapshot.drafts[scopedKey]?.text.count == CloudSyncEngine.maxDraftCharacters)

            // Cold sync with cloud preserves full 5,500-char local draft and never truncates it.
            h.store.syncWithCloudNow(showFeedback: false)
            #expect(h.scene.composerText == longDraft)
            #expect(h.store.draftsBySessionKey[scopedKey]?.text == longDraft)

            // Sending the 5,500-char draft deletes local draft and pushes tombstone to KVS.
            transport.responseHandler = { req in
                stagingJSONResponse(url: req.url!, body: #"{"success":true,"message_id":"srv-long","disposition":"started"}"#)
            }
            #expect(await h.scene.sendCurrentDraft())
            #expect(h.scene.composerText.isEmpty)
            #expect(h.store.draftsBySessionKey[scopedKey] == nil)
            #expect(AppStore.loadLocalDrafts(from: h.defaults)[scopedKey] == nil)

            // Cold relaunch + cloud sync never resurrects the sent draft.
            let relaunchedEnv = AppEnvironment(
                keychain: h.store.keychain,
                userDefaults: h.defaults,
                cloudStore: cloud,
                httpTransport: transport,
                stateCacheDirectory: h.rootDir,
                now: { clock.value },
                autoRestore: false,
                enableWebSocket: false,
                registerAsActive: false,
                wireSystemServices: false
            )
            let (_, relaunchedSession) = relaunchedEnv.replaceSession(
                reason: .switchAccount,
                state: .live,
                serverURL: h.store.serverURLString,
                username: "alice"
            )
            relaunchedSession.store.activateIdentity(serverURL: h.store.serverURLString, username: "alice")
            let relaunchedScene = relaunchedEnv.makeSceneSession()
            await relaunchedScene.selectSession(workspaceJid: "web:ios", sessionId: "s1", loadContent: false)
            relaunchedSession.store.syncWithCloudNow(showFeedback: false)
            #expect(relaunchedScene.composerText.isEmpty)
            #expect(relaunchedSession.store.draftsBySessionKey[scopedKey] == nil)

            // Remote update from another device refreshes SceneSession.composerText on syncWithCloudNow.
            let remoteUpdated = CloudSyncSnapshot(
                drafts: [scopedKey: SyncedDraft(text: "来自另一台设备的云草稿", updatedAt: clock.value.timeIntervalSince1970 + 100)]
            )
            _ = CloudSyncEngine(store: cloud).saveSnapshot(remoteUpdated, now: clock.value.timeIntervalSince1970 + 100)
            relaunchedSession.store.syncWithCloudNow(showFeedback: false)
            #expect(relaunchedScene.composerText == "来自另一台设备的云草稿")

            // Same-millisecond delete + rewrite with frozen clock must NOT be swallowed by tombstone.
            let frozenTime = Date(timeIntervalSince1970: 1_800_000_500)
            clock.value = frozenTime
            relaunchedScene.composerText = "先写后删"
            relaunchedScene.composerText = ""
            relaunchedScene.composerText = "同毫秒重写"
            relaunchedSession.store.saveLocalDrafts()
            #expect(relaunchedSession.store.draftsBySessionKey[scopedKey]?.text == "同毫秒重写")
            #expect(AppStore.loadLocalDrafts(from: h.defaults)[scopedKey]?.text == "同毫秒重写")
        }
    }

    @Test("Pasted blocks stay chips on validation failures and migrate cleanly from an empty workspace on select or auto-create")
    func pastedBlocksStayChipsOnValidationFailuresAndCarryFromEmptyWorkspace() async throws {
        try await withHarness(selectInitialSession: false) { h in
            let chip = HCPastedTextBlock(text: String(repeating: "L", count: 3_500))

            // 1. Empty workspace (no sessions, no activeSessionKey): paste stays in unkeyedPastedBlocks.
            h.store.workspaces = []
            h.store.sessionsByWorkspace = [:]
            h.scene.composerText = "说明"
            h.scene.composerPastedBlocks = [chip]
            #expect(h.scene.composerPastedBlocks == [chip])

            // Validation failure #1: no workspace available -> chip stays a chip, composerText untouched.
            #expect(await h.scene.sendCurrentDraft() == false)
            #expect(h.scene.composerText == "说明")
            #expect(h.scene.composerPastedBlocks == [chip])

            // Validation failure #2: auto-create session fails -> chip stays a chip, composerText untouched.
            h.store.workspaces = [WorkspaceGroup(jid: "web:empty", name: "Empty", folder: "empty")]
            h.scene.selectedWorkspaceJid = "web:empty"
            transport.responseHandler = { req in
                stagingJSONResponse(url: req.url!, status: 500, body: #"{"error":"create failed"}"#)
            }
            #expect(await h.scene.sendCurrentDraft() == false)
            #expect(h.scene.composerText == "说明")
            #expect(h.scene.composerPastedBlocks == [chip])

            // 2. Auto-create session succeeds -> chip migrates, sends merged content, and clears on persist.
            let sentBodies = LockedBox<[String]>([])
            transport.responseHandler = { req in
                if req.url?.path.hasSuffix("/sessions") == true {
                    return stagingJSONResponse(
                        url: req.url!,
                        body: #"{"session":{"id":"auto-s1","name":"新对话","status":"idle","created_at":"2026-12-06T02:00:00Z"}}"#
                    )
                }
                let json = try JSONDecoder().decode(HCJSON.self, from: stagingReadBody(req))
                sentBodies.withLock { $0.append(json["content"].string) }
                return stagingJSONResponse(url: req.url!, body: #"{"success":true,"message_id":"m-auto","disposition":"started"}"#)
            }
            #expect(await h.scene.sendCurrentDraft())
            #expect(h.scene.selectedSessionId == "auto-s1")
            #expect(h.scene.composerText.isEmpty)
            #expect(h.scene.composerPastedBlocks.isEmpty)
            #expect(sentBodies.value == ["说明\n\n\(chip.text)"])

            // 3. Unkeyed pasted block carries over when explicitly selecting a session.
            let freshScene = h.env.makeSceneSession()
            let carriedChip = HCPastedTextBlock(text: "带入已有会话的大粘贴块")
            freshScene.composerPastedBlocks = [carriedChip]
            await freshScene.selectSession(workspaceJid: "web:empty", sessionId: "auto-s1", loadContent: false)
            #expect(freshScene.composerPastedBlocks == [carriedChip])
            #expect(await freshScene.sendCurrentDraft())
            #expect(freshScene.composerPastedBlocks.isEmpty)
            #expect(sentBodies.value.last == "带入已有会话的大粘贴块")

            // 4. Workspace already has a session while selectedSessionId is nil, and outbox write fails:
            //    chip migrates into the resolved session and stays visible instead of vanishing.
            let fallbackScene = h.env.makeSceneSession()
            fallbackScene.selectedWorkspaceJid = "web:empty"
            let preservedChip = HCPastedTextBlock(text: "落盘失败不丢失的粘贴块")
            fallbackScene.composerPastedBlocks = [preservedChip]
            let outboxDir = try #require(h.store.outboxDirectory)
            try FileManager.default.createDirectory(at: outboxDir.appendingPathComponent("outbox.json"), withIntermediateDirectories: true)
            #expect(await fallbackScene.sendCurrentDraft() == false)
            #expect(fallbackScene.selectedSessionId == "auto-s1")
            #expect(fallbackScene.composerPastedBlocks == [preservedChip])
            #expect(fallbackScene.composerText.isEmpty)
            try FileManager.default.removeItem(at: outboxDir.appendingPathComponent("outbox.json"))
        }
    }

    @Test("stagingSessionKeys and isSubmittingDraft guard against double-submit and release window guard after outbox persist")
    func sendingGuardsPreventDoubleSubmitAndReleaseAfterOutboxPersistAcrossSessions() async throws {
        try await withHarness { h in
            let keyA = try #require(h.scene.activeSessionKey)
            let sceneB = h.env.makeSceneSession()
            await sceneB.selectSession(workspaceJid: "web:ios", sessionId: "s2", loadContent: false)

            // 1. stagingSessionKeys reflects in both SceneSession.isSending and AppStore.isSending for the target session only.
            h.store.selectedWorkspaceJid = "web:ios"
            h.store.selectedSessionId = "s1"
            h.store.stagingSessionKeys.insert(keyA)
            #expect(h.scene.isSending)
            #expect(h.store.isSending)
            #expect(!sceneB.isSending)
            h.store.stagingSessionKeys.remove(keyA)
            #expect(!h.scene.isSending)
            #expect(!h.store.isSending)

            // 2. Synchronous double-tap reservation blocks re-entrant sends until released.
            let token = try #require(h.scene.beginDraftSubmission())
            #expect(h.scene.isSubmittingDraft)
            #expect(h.scene.isSending)
            #expect(h.scene.beginDraftSubmission() == nil)
            h.scene.composerText = "被防重入拦截"
            #expect(await h.scene.sendCurrentDraft() == false)
            h.scene.endDraftSubmission(token)
            #expect(!h.scene.isSubmittingDraft)
            #expect(!h.scene.isSending)

            // 3. Once session A persists to outbox and awaits slow HTTP, session A stays isSending while
            //    switching the same window to session B allows sending immediately.
            let gateA = StagingTestGate()
            let sentSessionIds = LockedBox<[String]>([])
            transport.responseHandler = { req in
                let json = try JSONDecoder().decode(HCJSON.self, from: stagingReadBody(req))
                let agentId = json["agentId"].string
                sentSessionIds.withLock { $0.append(agentId) }
                if agentId == "s1" {
                    await gateA.arriveAndWait()
                }
                return stagingJSONResponse(url: req.url!, body: #"{"success":true,"message_id":"m-\#(agentId)","disposition":"started"}"#)
            }

            h.scene.composerText = "会话 A 慢发送"
            let taskA = Task { await h.scene.sendCurrentDraft() }
            await gateA.waitForArrival()

            #expect(h.scene.isSending)
            #expect(!h.scene.isSubmittingDraft)

            await h.scene.selectSession(workspaceJid: "web:ios", sessionId: "s2", loadContent: false)
            #expect(!h.scene.isSending)
            h.scene.composerText = "会话 B 立刻发送"
            #expect(await h.scene.sendCurrentDraft())
            #expect(h.scene.composerText.isEmpty)

            await gateA.release()
            #expect(await taskA.value)
            #expect(sentSessionIds.value.contains("s1"))
            #expect(sentSessionIds.value.contains("s2"))
        }
    }
}
