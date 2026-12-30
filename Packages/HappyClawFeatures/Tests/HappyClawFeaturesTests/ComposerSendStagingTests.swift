import Foundation
import HappyClawChatUI
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import HappyClawSession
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
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "u1", username: "alice"))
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
            relaunchedSession.store.reconcileAuthenticatedAccountUser(UserPublic(id: "u1", username: "alice"))
            let relaunchedScene = relaunchedEnv.makeSceneSession()
            await relaunchedScene.selectSession(workspaceJid: "web:ios", sessionId: "s1", loadContent: false)
            relaunchedSession.store.syncWithCloudNow(showFeedback: false)
            #expect(relaunchedScene.composerText.isEmpty)
            #expect(relaunchedSession.store.draftsBySessionKey[scopedKey] == nil)

            // Remote update from another device refreshes SceneSession.composerText on syncWithCloudNow.
            let remoteUpdated = CloudSyncSnapshot(
                drafts: [scopedKey: SyncedDraft(text: "来自另一台设备的云草稿", updatedAt: clock.value.timeIntervalSince1970 + 100)],
                draftOwnerUserIds: [scopedKey: "u1"]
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

    @Test("Review regressions: nil draftUpdatedAt ACK never wipes new draft; mid-createSession edits survive; stale token after rebind is ignored; legacy ACK and failed edit discard are safe")
    func reviewRegressionsNilDraftAckMidCreateEditsRebindTokenAndSiblingClear() async throws {
        let clock = LockedBox<Date>(Date(timeIntervalSince1970: 1_800_001_000))
        try await withHarness(now: { clock.value }) { h in
            let key = try #require(h.scene.activeSessionKey)
            let scopedKey = h.store.draftKey(key)

            // 1. Pasted-block-only send (composerText == "" -> submittedDraftUpdatedAt == nil):
            //    typing identical text while first send is in-flight must NOT be cleared on ACK.
            let gate1 = StagingTestGate()
            transport.responseHandler = { req in
                await gate1.arriveAndWait()
                return stagingJSONResponse(url: req.url!, body: #"{"success":true,"message_id":"m-paste","disposition":"started"}"#)
            }
            let pastedText = "纯粘贴块发送文本"
            h.scene.composerText = ""
            h.scene.composerPastedBlocks = [HCPastedTextBlock(text: pastedText)]
            let pasteTask = Task { await h.scene.sendCurrentDraft() }
            await gate1.waitForArrival()
            #expect(h.scene.composerPastedBlocks.isEmpty)

            // User types the exact same text while the first message is still in flight.
            h.scene.composerText = pastedText
            h.store.saveLocalDrafts()
            await gate1.release()
            #expect(await pasteTask.value)
            #expect(h.scene.composerText == pastedText)
            #expect(h.store.draftsBySessionKey[scopedKey]?.text == pastedText)

            // 2. Pre-upgrade legacy restored outbox entry (originWindow == nil, draftUpdatedAt == nil,
            //    draft.updatedAt < pending.createdAt) cleans up its legacy draft on ACK, while a newer
            //    draft with identical text (updatedAt >= pending.createdAt) is preserved.
            let legacyOlder = SyncedDraft(text: "升级前旧草稿", updatedAt: clock.value.timeIntervalSince1970 - 60)
            h.store.draftsBySessionKey[scopedKey] = legacyOlder
            h.scene.isSwitchingSessionDraft = true
            h.scene.composerText = legacyOlder.text
            h.scene.isSwitchingSessionDraft = false
            let legacyPending = PendingOutgoingMessage(
                id: "legacy-ack-1", sessionKey: key, content: legacyOlder.text, attachments: [], mode: .queue,
                timestamp: "2026-12-06T00:00:00Z", createdAt: clock.value, isSending: false,
                draftText: legacyOlder.text, draftUpdatedAt: nil, originWindow: nil
            )
            h.store.pendingOutgoing[legacyPending.id] = legacyPending
            h.store.acknowledgePendingMessage(legacyPending.id)
            #expect(h.store.draftsBySessionKey[scopedKey] == nil)
            #expect(h.scene.composerText.isEmpty)

            let newerSameText = SyncedDraft(text: "升级前旧草稿", updatedAt: clock.value.timeIntervalSince1970 + 10)
            h.store.draftsBySessionKey[scopedKey] = newerSameText
            h.scene.isSwitchingSessionDraft = true
            h.scene.composerText = newerSameText.text
            h.scene.isSwitchingSessionDraft = false
            let legacyPending2 = PendingOutgoingMessage(
                id: "legacy-ack-2", sessionKey: key, content: newerSameText.text, attachments: [], mode: .queue,
                timestamp: "2026-12-06T00:00:00Z", createdAt: clock.value, isSending: false,
                draftText: newerSameText.text, draftUpdatedAt: nil, originWindow: nil
            )
            h.store.pendingOutgoing[legacyPending2.id] = legacyPending2
            h.store.acknowledgePendingMessage(legacyPending2.id)
            #expect(h.store.draftsBySessionKey[scopedKey]?.text == newerSameText.text)
            #expect(h.scene.composerText == newerSameText.text)
            h.scene.composerText = ""

            // 3. Auto-create session in flight: user edits text, appends an image, and pastes a second chip
            //    while `createSession` awaits network -> live additions MUST survive both createSession and onPersisted.
            let createGate = StagingTestGate()
            let createScene = h.env.makeSceneSession()
            h.store.workspaces.append(WorkspaceGroup(jid: "web:auto", name: "Auto", folder: "auto"))
            createScene.selectedWorkspaceJid = "web:auto"
            let chip1 = HCPastedTextBlock(text: "首粘贴块")
            let chip2 = HCPastedTextBlock(text: "等待建会话时追加粘贴块")
            let img1 = OutgoingImageAttachment(id: "img-1", data: "QUFB")
            let img2 = OutgoingImageAttachment(id: "img-2", data: "QkJC")
            createScene.composerText = "hello"
            createScene.composerPastedBlocks = [chip1]
            createScene.composerAttachments = [img1]

            transport.responseHandler = { req in
                if req.url?.path.hasSuffix("/sessions") == true {
                    await createGate.arriveAndWait()
                    return stagingJSONResponse(
                        url: req.url!,
                        body: #"{"session":{"id":"auto-live","name":"自动建","status":"idle","created_at":"2026-12-06T03:00:00Z"}}"#
                    )
                }
                return stagingJSONResponse(url: req.url!, body: #"{"success":true,"message_id":"m-auto-live","disposition":"started"}"#)
            }
            let autoTask = Task { await createScene.sendCurrentDraft() }
            await createGate.waitForArrival()

            // User continues editing while createSession is suspended.
            createScene.composerText = "hello world"
            createScene.composerPastedBlocks.append(chip2)
            createScene.composerAttachments.append(img2)

            await createGate.release()
            #expect(await autoTask.value)
            #expect(createScene.selectedSessionId == "auto-live")
            #expect(createScene.composerText == "hello world")
            #expect(createScene.composerPastedBlocks == [chip2])
            #expect(createScene.composerAttachments == [img2])

            // 4. Stale submissionToken after account rebind must be rejected and never send new account's draft.
            let rebindScene = h.env.makeSceneSession()
            await rebindScene.selectSession(workspaceJid: "web:ios", sessionId: "s1", loadContent: false)
            let staleToken = try #require(rebindScene.beginDraftSubmission())
            let (_, nextSession) = h.env.replaceSession(
                reason: .switchAccount,
                state: .live,
                serverURL: "https://other.example.com",
                username: "bob"
            )
            rebindScene.rebind(to: nextSession)
            nextSession.store.workspaces = [WorkspaceGroup(jid: "web:bob", name: "Bob", folder: "bob")]
            nextSession.store.sessionsByWorkspace["web:bob"] = [SessionInfo(id: "b1", name: "Bob S1", status: "idle", createdAt: "2026-12-06T01:00:00Z")]
            await rebindScene.selectSession(workspaceJid: "web:bob", sessionId: "b1", loadContent: false)
            rebindScene.composerText = "Bob 的新草稿"
            #expect(await rebindScene.sendCurrentDraft(submissionToken: staleToken) == false)
            #expect(rebindScene.composerText == "Bob 的新草稿")
            #expect(nextSession.store.pendingOutgoing.isEmpty)

            // 5. editPendingMessage when discard's outbox persist fails leaves pending entry intact and does not pollute composer.
            //    Include a second pending entry so `persistPendingOutbox()` must write `outbox.json` (which fails on a directory).
            nextSession.store.activateIdentity(serverURL: "https://other.example.com", username: "bob")
            nextSession.store.reconcileAuthenticatedAccountUser(UserPublic(id: "u2", username: "bob"))
            let bobKey = try #require(rebindScene.activeSessionKey)
            let bobDir = try #require(nextSession.store.outboxDirectory)
            let failedItem = PendingOutgoingMessage(
                id: "fail-discard-1", sessionKey: bobKey, content: "无法删除的失败消息", attachments: [], mode: .queue,
                timestamp: "2026-12-06T00:00:00Z", createdAt: clock.value, isSending: false, draftText: "无法删除的失败消息"
            )
            let siblingPending = PendingOutgoingMessage(
                id: "fail-discard-2", sessionKey: bobKey, content: "队列中第二条", attachments: [], mode: .queue,
                timestamp: "2026-12-06T00:00:01Z", createdAt: clock.value.addingTimeInterval(1), isSending: false
            )
            nextSession.store.pendingOutgoing[failedItem.id] = failedItem
            nextSession.store.pendingOutgoing[siblingPending.id] = siblingPending
            rebindScene.composerText = ""
            try FileManager.default.createDirectory(at: bobDir.appendingPathComponent("outbox.json"), withIntermediateDirectories: true)
            rebindScene.editPendingMessage(failedItem.id)
            #expect(nextSession.store.pendingOutgoing[failedItem.id] != nil)
            #expect(rebindScene.composerText.isEmpty)
            try FileManager.default.removeItem(at: bobDir.appendingPathComponent("outbox.json"))
            nextSession.store.pendingOutgoing.removeAll()

            // 6. Sibling scene clearing draft during in-flight stageAttachments still lets originating scene clear its matching text.
            let siblingA = h.env.makeSceneSession()
            let siblingB = h.env.makeSceneSession()
            await siblingA.selectSession(workspaceJid: "web:bob", sessionId: "b1", loadContent: false)
            await siblingB.selectSession(workspaceJid: "web:bob", sessionId: "b1", loadContent: false)
            siblingA.composerText = "双窗口同步清空"
            siblingB.composerText = "双窗口同步清空"
            // Simulate sibling B clearing shared draft right before sibling A commits.
            nextSession.store.deleteDraft(for: bobKey)
            let clearedOnCommit = nextSession.store.draftsBySessionKey[nextSession.store.draftKey(bobKey)] == nil
            #expect(clearedOnCommit)
            transport.responseHandler = { req in
                stagingJSONResponse(url: req.url!, body: #"{"success":true,"message_id":"m-sib","disposition":"started"}"#)
            }
            nextSession.store.apiClient = nextSession.store.makeAPIClient(
                baseURL: URL(string: "https://other.example.com")!,
                sessionToken: "tok"
            )
            nextSession.store.connectionState = .connected(demo: false)
            #expect(await siblingA.sendCurrentDraft())
            #expect(siblingA.composerText.isEmpty)
        }
    }

    @Test("Round-2 review regressions: existingSid preserves target draft/attachments, mid-createSession switch never leaks chips/photos, selection merges unkeyed chips, and scene clear isolates by store")
    func roundTwoReviewRegressionsExistingSessionDraftPreservationAndSelectionLeakGuard() async throws {
        try await withHarness { h in
            let s1Key = "web:ios#agent:s1"
            let s1Scoped = h.store.draftKey(s1Key)

            // 1. Unkeyed send falling back to existing session `s1` preserves `s1`'s pre-existing draft & photo.
            let oldPhoto = OutgoingImageAttachment(id: "s1-old-photo", data: "QUFB")
            h.store.draftsBySessionKey[s1Scoped] = SyncedDraft(text: "s1 原有长草稿", updatedAt: 1_800_000_000)
            let unkeyedScene = h.env.makeSceneSession()
            unkeyedScene.attachmentsBySessionKey[s1Key] = [oldPhoto]
            unkeyedScene.selectedWorkspaceJid = "web:ios"
            unkeyedScene.selectedSessionId = nil
            unkeyedScene.composerText = "临时无主消息"

            transport.responseHandler = { req in
                stagingJSONResponse(url: req.url!, body: #"{"success":true,"message_id":"m-unkeyed","disposition":"started"}"#)
            }
            #expect(await unkeyedScene.sendCurrentDraft())
            #expect(h.store.draftsBySessionKey[s1Scoped]?.text == "s1 原有长草稿")
            #expect(unkeyedScene.composerText == "s1 原有长草稿")
            #expect(unkeyedScene.composerAttachments == [oldPhoto])
            #expect(unkeyedScene.attachmentsBySessionKey[s1Key] == [oldPhoto])

            // 2. Switching away during suspended `createSession` must NOT leak in-flight unkeyed image/chip into the target session.
            let createGate = StagingTestGate()
            h.store.workspaces.append(WorkspaceGroup(jid: "web:empty2", name: "Empty2", folder: "empty2"))
            let switchScene = h.env.makeSceneSession()
            switchScene.selectedWorkspaceJid = "web:empty2"
            switchScene.selectedSessionId = nil
            let flightChip = HCPastedTextBlock(text: "建会话在途粘贴块")
            let flightPhoto = OutgoingImageAttachment(id: "flight-photo", data: "QkJC")
            switchScene.composerPastedBlocks = [flightChip]
            switchScene.composerAttachments = [flightPhoto]

            transport.responseHandler = { req in
                if req.url?.path.hasSuffix("/sessions") == true {
                    await createGate.arriveAndWait()
                    return stagingJSONResponse(
                        url: req.url!,
                        body: #"{"session":{"id":"created-2","name":"新建2","status":"idle","created_at":"2026-12-06T03:00:00Z"}}"#
                    )
                }
                return stagingJSONResponse(url: req.url!, body: #"{"success":true,"message_id":"m-c2","disposition":"started"}"#)
            }
            let switchSend = Task { await switchScene.sendCurrentDraft() }
            await createGate.waitForArrival()

            await switchScene.selectSession(workspaceJid: "web:ios", sessionId: "s2", loadContent: false)
            #expect(switchScene.composerAttachments.isEmpty)
            #expect(switchScene.composerPastedBlocks.isEmpty)

            await createGate.release()
            #expect(await switchSend.value)
            #expect(switchScene.composerAttachments.isEmpty)
            #expect(switchScene.composerPastedBlocks.isEmpty)
            #expect(switchScene.attachmentsBySessionKey["web:ios#agent:s2"]?.isEmpty ?? true)
            #expect(switchScene.pastedBlocksBySessionKey["web:ios#agent:s2"]?.isEmpty ?? true)

            // 3. Selecting a session that already has pasted blocks merges `unkeyedPastedBlocks` instead of dropping them.
            let mergeScene = h.env.makeSceneSession()
            let blockA = HCPastedTextBlock(text: "已有粘贴块 A")
            let blockB = HCPastedTextBlock(text: "空工作区粘贴块 B")
            mergeScene.pastedBlocksBySessionKey[s1Key] = [blockA]
            mergeScene.composerPastedBlocks = [blockB]
            await mergeScene.selectSession(workspaceJid: "web:ios", sessionId: "s1", loadContent: false)
            #expect(mergeScene.composerPastedBlocks == [blockA, blockB])

            // 4. `clearCommittedDraftInScenes(store: ...)` never clears a scene bound to a different AppStore.
            let otherScene = h.env.makeSceneSession()
            let (_, otherSession) = h.env.replaceSession(
                reason: .switchAccount,
                state: .live,
                serverURL: "https://other2.example.com",
                username: "carol"
            )
            otherScene.rebind(to: otherSession)
            otherScene.selectedWorkspaceJid = "web:ios"
            otherScene.selectedSessionId = "s1"
            otherScene.composerText = "Carol 同名草稿"
            h.env.clearCommittedDraftInScenes(
                store: h.store,
                sessionKey: s1Key,
                submittedText: "Carol 同名草稿",
                sameRevision: true
            )
            #expect(otherScene.composerText == "Carol 同名草稿")
        }
    }

    @Test("Round-3 review regressions: draftClearedOnPersist blocks ACK wiping preserved drafts, deferred existingSid never clobbers on failure, sameRevision protects new drafts during async staging, and syncComposerDraftFromStore guards submitting and whitespace")
    func roundThreeReviewRegressionsDraftClearedOnPersistSameRevisionAndDeferredFallback() async throws {
        let clock = LockedBox<Date>(Date(timeIntervalSince1970: 1_800_002_000))
        try await withHarness(now: { clock.value }) { h in
            let s1Key = "web:ios#agent:s1"
            let s1Scoped = h.store.draftKey(s1Key)

            // 1. Blocker #1A: unkeyed fallback to `s1` with identical pre-existing draft "hello":
            //    outbox persist AND subsequent server ACK (even after disk reload) must NEVER delete `s1`'s "hello".
            h.store.draftsBySessionKey[s1Scoped] = SyncedDraft(text: "hello", updatedAt: clock.value.timeIntervalSince1970 - 500)
            let unkeyedSameText = h.env.makeSceneSession()
            unkeyedSameText.selectedWorkspaceJid = "web:ios"
            unkeyedSameText.selectedSessionId = nil
            unkeyedSameText.composerText = "hello"
            transport.responseHandler = { req in
                stagingJSONResponse(url: req.url!, body: #"{"success":true,"message_id":"m-same","disposition":"started"}"#)
            }
            #expect(await unkeyedSameText.sendCurrentDraft())
            #expect(h.store.draftsBySessionKey[s1Scoped]?.text == "hello")
            #expect(unkeyedSameText.composerText == "hello")

            // Verify `draftClearedOnPersist` round-trips through disk persistence so restart ACK also preserves "hello".
            let persistedFlagItem = PendingOutgoingMessage(
                id: "persisted-flag-1", sessionKey: s1Key, content: "hello", attachments: [], mode: .queue,
                timestamp: "2026-12-06T00:00:00Z", createdAt: clock.value, isSending: false,
                draftText: "hello", draftUpdatedAt: nil, originWindow: nil, draftClearedOnPersist: true
            )
            HCMessageOutboxStore.saveSync([persistedFlagItem], in: h.store.outboxDirectory, ownerUserId: "u1")
            h.store.loadPersistedOutbox()
            #expect(h.store.pendingOutgoing[persistedFlagItem.id]?.draftClearedOnPersist == true)
            h.store.acknowledgePendingMessage(persistedFlagItem.id)
            #expect(h.store.draftsBySessionKey[s1Scoped]?.text == "hello")

            // 2. Blocker #1B: multi-window pasted-block-only send matching window 2's draft text:
            //    neither onPersisted nor ACK may wipe window 2's unsent draft.
            let win2 = h.env.makeSceneSession()
            await win2.selectSession(workspaceJid: "web:ios", sessionId: "s1", loadContent: false)
            win2.composerText = "block text"
            h.scene.isSwitchingSessionDraft = true
            h.scene.composerText = ""
            h.scene.isSwitchingSessionDraft = false
            h.scene.composerPastedBlocks = [HCPastedTextBlock(text: "block text")]
            #expect(await h.scene.sendCurrentDraft())
            #expect(h.scene.composerPastedBlocks.isEmpty)
            #expect(win2.composerText == "block text")
            #expect(h.store.draftsBySessionKey[s1Scoped]?.text == "block text")

            // 3. Important #4A: unkeyed fallback to `s1` (which already has a draft) when outbox persist fails:
            //    must NOT switch `selectedSessionId` to `s1`, so further edits never clobber `s1`'s existing draft.
            let dir = try #require(h.store.outboxDirectory)
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("outbox.json"), withIntermediateDirectories: true)
            let deferredScene = h.env.makeSceneSession()
            deferredScene.selectedWorkspaceJid = "web:ios"
            deferredScene.selectedSessionId = nil
            deferredScene.composerText = "temp msg"
            #expect(await deferredScene.sendCurrentDraft() == false)
            #expect(deferredScene.selectedSessionId == nil)
            #expect(deferredScene.composerText == "temp msg")
            deferredScene.composerText = "temp msg edited"
            #expect(h.store.draftsBySessionKey[s1Scoped]?.text == "block text")
            try FileManager.default.removeItem(at: dir.appendingPathComponent("outbox.json"))

            // 4. Important #4B & Nit #7: `syncComposerDraftFromStore` skips while `isSubmittingDraft` is active
            //    and never clobbers whitespace-only typing when stored draft is empty.
            let token = try #require(win2.beginDraftSubmission())
            h.store.draftsBySessionKey[s1Scoped] = SyncedDraft(text: "cloud overwrite attempt", updatedAt: clock.value.timeIntervalSince1970 + 10)
            win2.syncComposerDraftFromStore()
            #expect(win2.composerText == "block text")
            win2.endDraftSubmission(token)
            win2.syncComposerDraftFromStore()
            #expect(win2.composerText == "cloud overwrite attempt")

            h.store.deleteDraft(for: s1Key)
            win2.isSwitchingSessionDraft = true
            win2.composerText = "   \n"
            win2.isSwitchingSessionDraft = false
            win2.syncComposerDraftFromStore()
            #expect(win2.composerText == "   \n")

            // 5. Important #3: deterministic async `stageAttachments` gate with `submittedDraftUpdatedAt == nil`
            //    while a new draft is written by another window -> `sameRevision` must be false and must NOT wipe it.
            let stageGate1 = StagingTestGate()
            let origStage = h.store.sharedData.stageOutboxAttachments
            h.store.sharedData.stageOutboxAttachments = { id, atts, dir in
                await stageGate1.arriveAndWait()
                return try await origStage(id, atts, dir)
            }
            let photoScene = h.env.makeSceneSession()
            await photoScene.selectSession(workspaceJid: "web:ios", sessionId: "s2", loadContent: false)
            let s2Key = "web:ios#agent:s2"
            let s2Scoped = h.store.draftKey(s2Key)
            h.store.draftsBySessionKey.removeValue(forKey: s2Scoped)
            photoScene.isSwitchingSessionDraft = true
            photoScene.composerText = "hello"
            photoScene.isSwitchingSessionDraft = false
            photoScene.composerAttachments = [OutgoingImageAttachment(id: "stage-photo", data: "QUFB")]
            let peerWin = h.env.makeSceneSession()
            await peerWin.selectSession(workspaceJid: "web:ios", sessionId: "s2", loadContent: false)
            let sendTask = Task { await photoScene.sendCurrentDraft() }
            await stageGate1.waitForArrival()
            #expect(h.store.stagingSessionKeys.contains(s2Key))
            peerWin.composerText = "hello"
            await stageGate1.release()
            #expect(await sendTask.value)
            h.store.sharedData.stageOutboxAttachments = origStage
            #expect(h.store.draftsBySessionKey[s2Scoped]?.text == "hello")
            #expect(peerWin.composerText == "hello")

            // 6. Important #2: `AppStore.sendCurrentDraft` captures `submittedDraftText` before `createSession`,
            //    preserving edits typed while `createSession` is hydrating session metadata.
            let appHydrateGate = StagingTestGate()
            h.store.workspaces.append(WorkspaceGroup(jid: "web:appauto", name: "AppAuto", folder: "appauto"))
            h.store.selectedWorkspaceJid = "web:appauto"
            h.store.selectedSessionId = nil
            h.store.composerText = "old"
            transport.responseHandler = { req in
                let path = req.url?.path ?? ""
                if path.hasSuffix("/sessions"), req.httpMethod == "POST" {
                    return stagingJSONResponse(
                        url: req.url!,
                        body: #"{"session":{"id":"app-s1","name":"App新建","status":"idle","created_at":"2026-12-06T03:00:00Z"}}"#
                    )
                }
                if path.contains("model") {
                    await appHydrateGate.arriveAndWait()
                    return stagingJSONResponse(url: req.url!, body: "{}")
                }
                if path.hasSuffix("/messages") {
                    return stagingJSONResponse(url: req.url!, body: #"{"success":true,"message_id":"m-app","disposition":"started"}"#)
                }
                return stagingJSONResponse(url: req.url!, body: "{}")
            }
            let appSendTask = Task { await h.store.sendCurrentDraft() }
            await appHydrateGate.waitForArrival()
            // `createSession` has already switched to `app-s1` and cleared `composerText`; user types a new edit now.
            h.store.composerText = "edited mid create"
            await appHydrateGate.release()
            #expect(await appSendTask.value)
            #expect(h.store.selectedSessionId == "app-s1")
            #expect(h.store.composerText == "edited mid create")
        }
    }

    @Test("Round-4 review regressions: >512KB truncated draft deletes cleanly on send, deferred existingSid overrideText restores draft and chips, mid-staging peer edit refreshes origin scene, and AppStore defers existingSid with draft")
    func roundFourReviewRegressionsOversizedDraftDeleteOverrideRestoreAndPeerMidStagingRefresh() async throws {
        try await withHarness { h in
            let s1Key = "web:ios#agent:s1"
            let s1Scoped = h.store.draftKey(s1Key)
            transport.responseHandler = { req in
                stagingJSONResponse(url: req.url!, body: #"{"success":true,"message_id":"m-r4","disposition":"started"}"#)
            }

            // 1. >512 KB local draft truncated by `saveLocalDrafts()` is still deleted cleanly on send (no zombie draft).
            let hugeText = String(repeating: "a", count: CloudSyncEngine.maxLocalDraftsTotalUTF8Bytes + 20_000)
            h.scene.composerText = hugeText
            h.store.saveLocalDrafts()
            let persistedTruncated = try #require(h.store.draftsBySessionKey[s1Scoped]?.text)
            #expect(persistedTruncated.utf8.count <= CloudSyncEngine.maxLocalDraftsTotalUTF8Bytes)
            #expect(await h.scene.sendCurrentDraft())
            #expect(h.scene.composerText.isEmpty)
            #expect(h.store.draftsBySessionKey[s1Scoped] == nil)
            #expect(AppStore.loadLocalDrafts(from: h.defaults)[s1Scoped] == nil)

            // 2. `deferredSelectExistingSession` with `overrideText != nil` restores `s1`'s existing draft AND migrates `unkeyedPastedBlocks`.
            h.store.draftsBySessionKey[s1Scoped] = SyncedDraft(text: "s1 已保存长草稿", updatedAt: 1_800_000_000)
            let overrideScene = h.env.makeSceneSession()
            overrideScene.selectedWorkspaceJid = "web:ios"
            overrideScene.selectedSessionId = nil
            let unkeyedChip = HCPastedTextBlock(text: "待保留的无主粘贴块")
            overrideScene.composerPastedBlocks = [unkeyedChip]
            #expect(await overrideScene.sendCurrentDraft(overrideText: "快捷建议消息"))
            #expect(overrideScene.selectedSessionId == "s1")
            #expect(overrideScene.composerText == "s1 已保存长草稿")
            #expect(overrideScene.composerPastedBlocks == [unkeyedChip])
            #expect(overrideScene.unkeyedPastedBlocks.isEmpty)
            #expect(h.store.draftsBySessionKey[s1Scoped]?.text == "s1 已保存长草稿")

            // 3. Deterministic mid-staging peer edit updates originating scene from stale `submittedRaw` to the newer peer draft.
            let stageGate2 = StagingTestGate()
            let origStage2 = h.store.sharedData.stageOutboxAttachments
            h.store.sharedData.stageOutboxAttachments = { id, atts, dir in
                await stageGate2.arriveAndWait()
                return try await origStage2(id, atts, dir)
            }
            let winA = h.env.makeSceneSession()
            let winB = h.env.makeSceneSession()
            await winA.selectSession(workspaceJid: "web:ios", sessionId: "s2", loadContent: false)
            await winB.selectSession(workspaceJid: "web:ios", sessionId: "s2", loadContent: false)
            let s2Key = "web:ios#agent:s2"
            winA.composerText = "origin text"
            winA.composerAttachments = [OutgoingImageAttachment(id: "peer-stage-photo", data: "QkJC")]
            let sendA = Task { await winA.sendCurrentDraft() }
            await stageGate2.waitForArrival()
            #expect(h.store.stagingSessionKeys.contains(s2Key))
            winB.composerText = "winB newer edit"
            await stageGate2.release()
            #expect(await sendA.value)
            h.store.sharedData.stageOutboxAttachments = origStage2
            #expect(winA.composerText == "winB newer edit")
            #expect(winB.composerText == "winB newer edit")

            // 4. `AppStore.sendCurrentDraft` defers `existingSid` selection when target already has a draft and preserves it on failure.
            let dir = try #require(h.store.outboxDirectory)
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("outbox.json"), withIntermediateDirectories: true)
            h.store.selectedWorkspaceJid = "web:ios"
            h.store.selectedSessionId = nil
            h.store.composerText = "store unkeyed temp"
            #expect(await h.store.sendCurrentDraft() == false)
            #expect(h.store.selectedSessionId == nil)
            #expect(h.store.draftsBySessionKey[s1Scoped]?.text == "s1 已保存长草稿")
            try FileManager.default.removeItem(at: dir.appendingPathComponent("outbox.json"))
        }
    }

    @Test("Round-5 review regressions: SQLite LocalStore preserves draftClearedOnPersist across cold restart, cloud push never truncates/evicts live composer, and mid-staging edit in deferred fallback does not switch session")
    func roundFiveReviewRegressionsSQLiteFlagCloudLiveDraftProtectionAndDeferredMidEdit() async throws {
        let clock = LockedBox<Date>(Date(timeIntervalSince1970: 1_800_003_000))
        let cloud = InMemoryKeyValueCloudStore()
        try await withHarness(cloud: cloud, iCloudSyncEnabled: true, now: { clock.value }) { h in
            let s1Key = "web:ios#agent:s1"
            let s1Scoped = h.store.draftKey(s1Key)

            // 1. SQLite LocalOutboxEntry preserves `draftClearedOnPersist` across write, status update, and cold reopen.
            let sqliteRoot = h.rootDir.appendingPathComponent("round5-sqlite", isDirectory: true)
            let accountKey = try AccountIdentityKey(serverURL: "https://staging.example.com", userId: "alice")
            let localStore = try LocalStore.open(account: accountKey, rootDirectory: sqliteRoot, now: clock.value)
            let pending = PendingOutgoingMessage(
                id: "sqlite-cleared-1", sessionKey: s1Key, content: "hello", attachments: [], mode: .queue,
                timestamp: "2026-12-06T00:00:00Z", createdAt: clock.value, isSending: false,
                draftText: "hello", draftUpdatedAt: nil, originWindow: nil, draftClearedOnPersist: true
            )
            let router = EventRouter()
            await router.attach(localStore: localStore)
            try await router.commitOutboxUpsert(pending.asLocalOutboxEntry())
            router.enqueueOutboxStatusUpdate(clientMessageId: pending.id, error: "offline", autoRetryCount: 1, canAutoRetry: true)
            await router.drainPendingWrites()
            router.resetForAccountUserChange(temporaryStore: nil)
            try await localStore.close()

            let reopenedStore = try LocalStore.open(account: accountKey, rootDirectory: sqliteRoot, now: clock.value)
            let restoredEntry = try #require(try await reopenedStore.reader.fetchOutbox().first { $0.clientMessageId == pending.id })
            #expect(restoredEntry.draftClearedOnPersist == true)
            #expect(restoredEntry.error == "offline")
            #expect(restoredEntry.autoRetryCount == 1)
            #expect(restoredEntry.canAutoRetry == true)
            let restoredPending = restoredEntry.asPendingOutgoingMessage(now: clock.value)
            #expect(restoredPending.draftClearedOnPersist == true)
            h.store.draftsBySessionKey[s1Scoped] = SyncedDraft(text: "hello", updatedAt: clock.value.timeIntervalSince1970 - 100)
            h.store.pendingOutgoing[restoredPending.id] = restoredPending
            h.store.acknowledgePendingMessage(restoredPending.id)
            #expect(h.store.draftsBySessionKey[s1Scoped]?.text == "hello")
            try await reopenedStore.close()

            // 2. Cloud push/sync never truncates active >512 KB composerText or wipes a sibling window's capacity-evicted draft.
            let hugeActive = String(repeating: "x", count: CloudSyncEngine.maxLocalDraftsTotalUTF8Bytes + 30_000)
            h.scene.composerText = hugeActive
            h.store.pushCloudSnapshotIfEnabled()
            #expect(h.scene.composerText == hugeActive)

            let winS1 = h.env.makeSceneSession()
            let winS2 = h.env.makeSceneSession()
            await winS1.selectSession(workspaceJid: "web:ios", sessionId: "s1", loadContent: false)
            await winS2.selectSession(workspaceJid: "web:ios", sessionId: "s2", loadContent: false)
            let draft300K = String(repeating: "A", count: 300_000)
            let draft300KB = String(repeating: "B", count: 300_000)
            winS1.composerText = draft300K
            clock.value = clock.value.addingTimeInterval(5)
            winS2.composerText = draft300KB
            h.store.pushCloudSnapshotIfEnabled()
            #expect(winS1.composerText == draft300K)
            #expect(winS2.composerText == draft300KB)

            // 3. Deferred existingSid fallback: editing composerText during async `stageAttachments` keeps window unkeyed
            //    so `s1`'s existing draft is never overwritten on the next keystroke.
            h.store.draftsBySessionKey[s1Scoped] = SyncedDraft(text: "s1 protected draft", updatedAt: clock.value.timeIntervalSince1970)
            let stageGate = StagingTestGate()
            let origStage = h.store.sharedData.stageOutboxAttachments
            h.store.sharedData.stageOutboxAttachments = { id, atts, dir in
                await stageGate.arriveAndWait()
                return try await origStage(id, atts, dir)
            }
            transport.responseHandler = { req in
                stagingJSONResponse(url: req.url!, body: #"{"success":true,"message_id":"m-def-edit","disposition":"started"}"#)
            }
            let defScene = h.env.makeSceneSession()
            defScene.selectedWorkspaceJid = "web:ios"
            defScene.selectedSessionId = nil
            defScene.composerText = "temp"
            defScene.composerAttachments = [OutgoingImageAttachment(id: "def-photo", data: "QUFB")]
            let defTask = Task { await defScene.sendCurrentDraft() }
            await stageGate.waitForArrival()
            defScene.composerText = "temp 2"
            await stageGate.release()
            #expect(await defTask.value)
            h.store.sharedData.stageOutboxAttachments = origStage
            #expect(defScene.selectedSessionId == nil)
            #expect(defScene.composerText == "temp 2")
            defScene.composerText = "temp 2 more"
            #expect(h.store.draftsBySessionKey[s1Scoped]?.text == "s1 protected draft")
        }
    }
}
