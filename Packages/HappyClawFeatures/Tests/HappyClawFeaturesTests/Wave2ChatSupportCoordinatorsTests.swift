import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures
#if canImport(AppKit) && !canImport(UIKit)
import AppKit
#endif

/// The handler announces its arrival before suspending. Finishing the release stream
/// also works if the test releases it just before the handler starts iterating.
private struct ChatSupportGate: Sendable {
    private let entered = AsyncStream<Void>.makeStream()
    private let release = AsyncStream<Void>.makeStream()

    func hold() async {
        entered.continuation.yield(())
        entered.continuation.finish()
        for await _ in release.stream {}
    }

    func waitForRequest() async {
        for await _ in entered.stream { return }
        Issue.record("Operation returned before reaching its request gate")
    }

    func operationFinished() { entered.continuation.finish() }

    func resume() { release.continuation.finish() }
}

@MainActor
private final class RecordingInboxBadge: PendingBadgeAuthorizing {
    var counts: [Int] = []
    func requestBadgePermission() async throws -> Bool { true }
    func setCount(_ count: Int) async throws { counts.append(count) }
}

@MainActor
@Suite("Wave 2 chat support coordinators")
struct Wave2ChatSupportCoordinatorsTests {
    private typealias Traces = TurnTraceAndFollowUpsCoordinator
    private typealias Cache = SessionMessageCacheCoordinator
    private typealias Anchors = ReadAnchorCoordinator
    private typealias Inbox = InboxWorkflowCoordinator

    private let key = "web:w#agent:s"
    private let directory: URL
    private let transport: StubHTTPTransport
    private let store: AppStore

    init() throws {
        let name = "chat-support-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: name))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        let stub = StubHTTPTransport()
        let app = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), httpTransport: stub,
            stateCacheDirectory: root, outboxDirectory: root.appendingPathComponent("outbox"),
            autoRestore: false, enableWebSocket: false
        )
        let url = try #require(URL(string: "https://chat.example"))
        app.activateIdentity(serverURL: url.absoluteString, username: "alice")
        app.currentUser = UserPublic(id: "alice", username: "alice", role: "member")
        app.apiClient = app.makeAPIClient(baseURL: url, sessionToken: "test", enableResponseCache: false)
        app.connectionState = .connected(demo: false)
        app.selectedWorkspaceJid = "web:w"
        app.selectedSessionId = "s"
        directory = root
        transport = stub
        store = app
    }

    private func cleanUp() {
        store.taskScope.cancelAll()
        HCStateCache.flush()
        try? FileManager.default.removeItem(at: directory)
    }

    private func message(_ id: String, sender: String = "alice", turn: String? = nil, trace: Bool = true) -> ChatMessage {
        ChatMessage(id: id, chatJid: key, sender: sender, senderName: sender, content: id,
                    timestamp: "2026-12-12T15:43:00Z", isFromMe: turn != nil,
                    turnId: turn, hasTrace: turn != nil && trace)
    }

    private func queued(_ id: String) -> QueuedFollowUp {
        QueuedFollowUp(id: id, chatJid: key, sender: "alice", senderName: "alice",
                       content: "edited", timestamp: "2026-12-12T15:43:00Z", deliveryStatus: "queued")
    }

    @Test func overlappingTraceLoadsShareOneRequest() async {
        defer { cleanUp() }
        let gate = ChatSupportGate()
        let calls = LockedBox(0)
        transport.statusBodyHandler = { _ in
            calls.withLock { $0 += 1 }
            await gate.hold()
            return (200, #"{"turn_id":"t","thinking":"done"}"#)
        }
        let row = message("m", turn: "t")
        let cacheKey = store.turnTraceCacheKey(chatJid: key, turnId: "t")
        let first = Task { @MainActor in
            defer { gate.operationFinished() }
            await Traces.loadTurnTrace(for: row, store: store)
        }
        await gate.waitForRequest()
        #expect(store.turnTraceLoadingKeys.contains(cacheKey))
        #expect(store.turnTraceInFlightTasks[cacheKey] != nil)
        // The release cannot run on the main actor until the second call suspends.
        let release = Task { @MainActor in gate.resume() }
        await Traces.loadTurnTrace(for: row, force: true, store: store)
        await release.value
        await first.value
        #expect(calls.value == 1)
        #expect(store.turnTracesByKey[cacheKey]?.thinking == "done")
        #expect(store.turnTraceInFlightTasks.isEmpty)
        #expect(store.turnTraceLoadingKeys.isEmpty)
        #expect(store.turnTraceFailedKeys.isEmpty)
    }

    @Test func prefetchOnlyLoadsEligibleRowsAndFailsSilently() async {
        defer { cleanUp() }
        let paths = LockedBox<[String]>([])
        transport.statusBodyHandler = { request in
            paths.withLock { $0.append(request.url?.lastPathComponent ?? "") }
            return (403, #"{"error":"denied"}"#)
        }
        let target = message("m", turn: "target")
        let targetKey = store.turnTraceCacheKey(chatJid: key, turnId: "target")
        store.turnTracesByKey[store.turnTraceCacheKey(chatJid: key, turnId: "cached")] = TurnTraceData(turnId: "cached")
        store.turnTraceLoadingKeys.insert(store.turnTraceCacheKey(chatJid: key, turnId: "loading"))
        store.messagesBySessionKey[key] = [
            target, message("c", turn: "cached"), message("l", turn: "loading"),
            message("n", turn: "none", trace: false), message("user")
        ]
        Traces.scheduleTurnTracePrefetch(for: key, store: store)
        await store.tracePrefetchTask?.value
        #expect(paths.value == ["target"])
        #expect(store.turnTraceFailedKeys.isEmpty)
        await Traces.loadTurnTrace(for: target, store: store)
        #expect(store.turnTraceFailedKeys.contains(targetKey))
        #expect(!store.turnTraceLoadingKeys.contains(targetKey))
    }

    @Test func readOnlyInterruptPromotesAsSteerAndSurvivesQueueReload() async throws {
        defer { cleanUp() }
        let body = try JSONEncoder().encode(["items": [queued("q")]])
        transport.handler = { request in
            if request.url?.lastPathComponent == "action" {
                return StubHTTPTransport.response(for: request, body: #"{"ok":true,"state":"steered"}"#)
            }
            return StubHTTPTransport.response(for: request, data: body)
        }
        store.workspaces = [WorkspaceGroup(jid: "web:w", name: "W", folder: "w", canModify: false)]
        store.messagesBySessionKey[key] = [message("q")]
        await Traces.loadFollowUps(store: store)
        #expect(store.followUpsBySessionKey[key]?.first?.id == "q")
        #expect(store.messagesBySessionKey[key]?.first?.content == "edited")
        let accepted = await Traces.actOnFollowUp(messageId: "q", action: .interruptAndRun, store: store)
        #expect(accepted)
        #expect(store.platformToast == "当前工作区无权中断运行，已改为引导运行")
        #expect(store.followUpsBySessionKey[key]?.first?.deliveryStatus == "promoting")
        #expect(store.followUpsBySessionKey[key]?.first?.deliveryMode == FollowUpQueueAction.steer.rawValue)
        #expect(store.actingFollowUpIds.isEmpty)
    }

    @Test func successfulCancellationReloadsTheRemainingQueue() async throws {
        defer { cleanUp() }
        let remaining = try JSONEncoder().encode(["items": [queued("next")]])
        store.followUpsBySessionKey[key] = [queued("q")]
        transport.handler = { request in
            if request.httpMethod == "POST" {
                return StubHTTPTransport.response(for: request, body: #"{"ok":true,"state":"cancelled"}"#)
            }
            return StubHTTPTransport.response(for: request, data: remaining)
        }
        let accepted = await Traces.actOnFollowUp(messageId: "q", action: .cancel, sessionKey: key, store: store)
        #expect(accepted)
        #expect(store.followUpsBySessionKey[key]?.map(\.id) == ["next"])
        #expect(store.actingFollowUpIds.isEmpty)
    }

    @Test func rejectedCancellationRollsBackWithoutLosingConcurrentChanges() async {
        defer { cleanUp() }
        let gate = ChatSupportGate()
        transport.statusBodyHandler = { request in
            if request.url?.lastPathComponent == "action" {
                await gate.hold()
                return (200, #"{"ok":false,"message":"rejected"}"#)
            }
            // A failed reload leaves the local rollback observable.
            return (403, #"{"error":"offline"}"#)
        }
        store.followUpsBySessionKey[key] = [queued("q")]
        let action = Task { @MainActor in
            defer { gate.operationFinished() }
            return await Traces.actOnFollowUp(messageId: "q", action: .cancel, store: store)
        }
        await gate.waitForRequest()
        #expect(store.actingFollowUpIds.contains("q"))
        #expect(store.followUpsBySessionKey[key]?.isEmpty == true)
        store.followUpsBySessionKey[key] = [queued("new")]
        gate.resume()
        let accepted = await action.value
        #expect(!accepted)
        #expect(store.followUpsBySessionKey[key] == [queued("q"), queued("new")])
        #expect(store.actingFollowUpIds.isEmpty)
        #expect(store.platformToast == "rejected")
    }

    @Test func hydrationSeedsOnlyPersistableMessages() async {
        defer { cleanUp() }
        let rows = [message("saved"), message("reply-x"), message("pending-x"), message("local-x")]
        #expect(!Cache.isEphemeralMessage(rows[0]))
        for row in rows.dropFirst() { #expect(Cache.isEphemeralMessage(row)) }
        let expected = Cache.sessionMessagesCacheKey(for: key, store: store)
        let root = store.stateCacheDirectory
        await Cache.hydrateCachedMessagesAsync(for: key, loader: { cacheKey, directory in
            guard cacheKey == expected, directory == root else { return nil }
            return rows
        }, store: store)
        #expect(store.messagesBySessionKey[key] == [rows[0]])
        #expect(store.cachePlaceholderIdsBySessionKey[key] == Set(["saved"]))
    }

    @Test(arguments: [true, false])
    func staleHydrationIsDiscarded(changeUser: Bool) async {
        defer { cleanUp() }
        let gate = ChatSupportGate()
        let row = message("stale")
        let hydration = Task { @MainActor in
            defer { gate.operationFinished() }
            await Cache.hydrateCachedMessagesAsync(for: key, loader: { _, _ in
                await gate.hold()
                return [row]
            }, store: store)
        }
        await gate.waitForRequest()
        if changeUser {
            store.sharedData.messageCacheUserEpoch &+= 1
        } else {
            Cache.markAuthoritativeMessageReconcile(for: key, store: store)
        }
        gate.resume()
        await hydration.value
        #expect(store.messagesBySessionKey[key] == nil)
        #expect(store.cachePlaceholderIdsBySessionKey[key] == nil)
    }

    @Test func diskWriteFlushAndEvictionUseLatestSnapshot() {
        defer { cleanUp() }
        let cacheKey = Cache.sessionMessagesCacheKey(for: key, store: store)
        func snapshot() -> [String]? {
            HCStateCache.flush()
            return HCStateCache.load(cacheKey, as: [ChatMessage].self, in: store.stateCacheDirectory)?.map(\.id)
        }
        store.messagesBySessionKey[key] = [message("first"), message("local-x")]
        Cache.persistCachedMessages(for: key, store: store)
        #expect(snapshot() == ["first"])
        Cache.schedulePersistCachedMessages(for: key, store: store)
        #expect(store.messageCachePersistTasks[key] != nil)
        store.messagesBySessionKey[key] = [message("latest")]
        Cache.flushPendingMessageCachePersist(for: key, store: store)
        #expect(store.messageCachePersistTasks[key] == nil)
        #expect(snapshot() == ["latest"])
        Cache.evictCachedMessages(for: key, store: store)
        #expect(snapshot() == nil)
        let now = ContinuousClock.Instant.now
        #expect(MessageCacheWritePolicy.wait(since: nil, now: now, delay: .seconds(2)) == .seconds(2))
        #expect(MessageCacheWritePolicy.wait(since: now - .seconds(9), now: now, delay: .seconds(2)) == .seconds(51))
    }

    @Test func anchorsPersistRefreshHourlyAndIgnoreHiddenRows() {
        defer { cleanUp() }
        let start = Date(timeIntervalSinceReferenceDate: 10_000)
        let defaults = store.userDefaults
        let storageKey = Anchors.readAnchorsDefaultsKey(for: store)
        store.messagesBySessionKey[key] = [message("q"), message("last")]
        Anchors.rememberReadAnchor("q", for: key, now: start, store: store)
        #expect(Anchors.loadLastReadAnchors(from: defaults, key: storageKey)[key] ==
                StoredReadAnchor(messageId: "q", updatedAt: start))
        #expect(Anchors.initialScrollPlacement(for: key, store: store) == .anchor(messageId: "q"))
        Anchors.rememberReadAnchor("q", for: key, now: start.addingTimeInterval(3599), store: store)
        #expect(store.lastReadAnchorBySessionKey[key]?.updatedAt == start)
        let refreshed = start.addingTimeInterval(3600)
        Anchors.rememberReadAnchor("q", for: key, now: refreshed, store: store)
        #expect(Anchors.loadLastReadAnchors(from: defaults, key: storageKey)[key]?.updatedAt == refreshed)
        store.followUpsBySessionKey[key] = [queued("q")]
        #expect(Anchors.initialScrollPlacement(for: key, store: store) == .bottom)
        Anchors.rememberReadAnchor(nil, for: key, store: store)
        #expect(store.lastReadAnchorBySessionKey.isEmpty)
        #expect(Anchors.loadLastReadAnchors(from: defaults, key: storageKey).isEmpty)
    }

    @Test func trimKeepsNewestAndLegacyCleanupPreservesScopedData() {
        defer { cleanUp() }
        let limit = AppStore.lastReadAnchorsLimit
        for index in (0..<(limit + 3)).reversed() {
            store.lastReadAnchorBySessionKey["s-\(index)"] = StoredReadAnchor(
                messageId: "m", updatedAt: Date(timeIntervalSinceReferenceDate: Double(index))
            )
        }
        Anchors.trimLastReadAnchors(store: store)
        let times = store.lastReadAnchorBySessionKey.values.map { $0.updatedAt.timeIntervalSinceReferenceDate }
        #expect(times.count == limit)
        #expect(times.min() == 3)
        #expect(times.max() == Double(limit + 2))
        let defaults = store.userDefaults
        let legacy = AppStore.lastReadAnchorsDefaultsKey
        defaults.set(Data([1]), forKey: legacy)
        Anchors.saveLastReadAnchors(store: store)
        Anchors.discardLegacyReadAnchors(in: defaults)
        #expect(defaults.object(forKey: legacy) == nil)
        #expect(defaults.data(forKey: store.readAnchorsDefaultsKey) != nil)
        Anchors.clearLastReadAnchors(store: store)
        #expect(store.lastReadAnchorBySessionKey.isEmpty)
        #expect(defaults.data(forKey: store.readAnchorsDefaultsKey) == nil)
    }

    @Test func deletePermissionsAndSocketRemoval() async {
        defer { cleanUp() }
        let own = message("own")
        let other = message("other", sender: "bob")
        #expect(Inbox.canDeleteMessage(own, store: store))
        #expect(!Inbox.canDeleteMessage(other, store: store))
        #expect(!Inbox.canDeleteMessage(message("assistant", turn: "t"), store: store))
        store.currentUser = UserPublic(id: "alice", username: "alice", role: "admin")
        #expect(Inbox.canDeleteMessage(other, store: store))
        store.pendingOutgoing[own.id] = PendingOutgoingMessage(
            id: own.id, sessionKey: key, content: own.content, attachments: [],
            mode: .queue, timestamp: own.timestamp, isSending: true
        )
        #expect(!Inbox.canDeleteMessage(own, store: store))
        store.pendingOutgoing = [:]
        store.messagesBySessionKey[key] = [own, other]
        transport.statusBodyHandler = { _ in (403, #"{"error":"denied"}"#) }
        await Inbox.deleteMessage(other, store: store)
        #expect(store.chatError != nil)
        #expect(store.messagesBySessionKey[key] == [own, other])
        transport.statusBodyHandler = { _ in (200, #"{"success":true}"#) }
        await Inbox.deleteMessage(other, store: store)
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["own"])
    }

    @Test func inboxNavigationRequiresASession() async {
        defer { cleanUp() }
        store.chatInboxPresented = true
        await Inbox.openInboxSession("web:w", store: store)
        #expect(store.chatInboxPresented)
        #expect(store.platformToast == "该记录尚未关联会话")
        store.apiClient = nil
        store.workspaces = [WorkspaceGroup(jid: "web:b", name: "B", folder: "b")]
        store.sessionsByWorkspace["web:b"] = [SessionInfo(id: "next", name: "Next", createdAt: "")]
        await Inbox.openInboxSession("web:b#agent:next", store: store)
        #expect(!store.chatInboxPresented)
        #expect(store.activeSessionKey == "web:b#agent:next")
        #expect(store.selectedTab == .chat)
    }

    @Test func overlappingRefreshesRunOneFollowUpAndUpdateBadge() async {
        defer { cleanUp() }
        let gate = ChatSupportGate()
        let requests = LockedBox(0)
        let badge = RecordingInboxBadge()
        store.badgeAuthorization = badge
        store.pendingBadgeEnabled = true
        transport.statusBodyHandler = { request in
            switch request.url?.path {
            case "/api/work-items":
                requests.withLock { $0 += 1 }
                await gate.hold()
                return (200, #"{"items":[{"id":"w","title":"Approve","status":"waiting_human"}]}"#)
            case "/api/inbox/pending-questions": return (200, #"{"questions":[]}"#)
            case "/api/groups": return (200, #"{"groups":{}}"#)
            case "/api/automations": return (200, #"{"automations":[]}"#)
            default: return (200, #"{"messages":[]}"#)
            }
        }
        let first = Task { @MainActor in
            defer { gate.operationFinished() }
            await Inbox.refreshInbox(skipWorkspacesRefresh: true, store: store)
        }
        await gate.waitForRequest()
        #expect(store.isRefreshingInbox)
        await Inbox.refreshInbox(store: store)
        await Inbox.refreshInbox(store: store)
        #expect(store.inboxRefreshPending)
        gate.resume()
        await first.value
        await store.badgeUpdateTask?.value
        #expect(requests.value == 2)
        #expect(!store.isRefreshingInbox)
        #expect(!store.inboxRefreshPending)
        #expect(Inbox.inboxItems(store: store).map(\.id) == ["approval-w"])
        #expect(Inbox.pendingInboxCount(store: store) == 1)
        #expect(badge.counts == [1])
    }

    @Test func modelOptionsInboxTraceAndSettledTodos() async {
        defer { cleanUp() }
        transport.statusBodyHandler = { request in
            if request.url?.lastPathComponent == "model-options" {
                return (200, #"{"options":[{"id":"c","name":"Connection","model":"model-a","models":[{"id":"model-a"}]}]}"#)
            }
            return (200, #"{"turn_id":"t","thinking":"reason"}"#)
        }
        await Inbox.loadSessionCreationModels(workspaceJid: "web:w", store: store)
        #expect(store.modelOptionsByWorkspace["web:w"]?.map(\.model) == ["model-a"])
        await Inbox.loadInboxTrace(chatJid: key, turnId: "t", store: store)
        let cacheKey = store.turnTraceCacheKey(chatJid: key, turnId: "t")
        #expect(store.turnTracesByKey[cacheKey]?.thinking == "reason")
        #expect(store.workflowBusyKeys.isEmpty)
        let step = StreamingStep(
            id: "tc-1", kind: .tool, at: 1, status: .done, toolUseId: "tc-1",
            toolInput: #"{"subject":"Review"}"#, toolName: "TaskCreate",
            resultPreview: "Task #1 created successfully"
        )
        store.messagesBySessionKey[key] = [
            ChatMessage(id: "m", chatJid: key, sender: "bot", senderName: "Bot",
                        content: "Plan", timestamp: "today", isFromMe: true, steps: [step])
        ]
        #expect(Inbox.activeTodos(store: store) == [TodoItem(id: "1", content: "Review", status: "pending")])
    }

    @Test func appStoreForwardsAllFourDomains() async {
        defer { cleanUp() }
        let row = message("saved", turn: "t")
        await store.hydrateCachedMessagesAsync(for: key, loader: { _, _ in [row] })
        #expect(store.messagesBySessionKey[key] == [row])
        #expect(store.messageCacheKey(for: key) == store.sessionMessagesCacheKey(for: key))
        store.rememberReadAnchor(row.id, for: key)
        #expect(store.initialScrollPlacement(for: key) == .anchor(messageId: row.id))
        transport.statusBodyHandler = { _ in (200, #"{"turn_id":"t","thinking":"loaded"}"#) }
        await store.loadTurnTrace(for: row)
        #expect(store.turnTrace(for: row)?.thinking == "loaded")
        #expect(store.canDeleteMessage(message("mine")))
        #expect(store.pendingInboxCount == 0)
        let applied = await store.workflowRequest(key: "smoke", fetch: { 42 }, apply: { value in
            #expect(value == 42)
        })
        #expect(applied)
    }

    @Test(arguments: [true, false])
    func loadFollowUpsRejectsStaleAndCoalescedResponsesAfterWebSocketMutation(useDeletion: Bool) async throws {
        defer { cleanUp() }
        let firstStarted = AsyncStream.makeStream(of: Void.self)
        let secondStarted = AsyncStream.makeStream(of: Bool.self)
        let releaseFirst = AsyncStream.makeStream(of: Void.self)
        defer {
            firstStarted.continuation.finish()
            secondStarted.continuation.finish()
            releaseFirst.continuation.finish()
        }
        let queued = QueuedFollowUp(
            id: "fu-stale", chatJid: key, sender: "u1", senderName: "Me",
            content: "queued item", timestamp: "2026-12-28T00:00:00Z",
            deliveryStatus: "queued", deliveryMode: "queue"
        )
        store.followUpsBySessionKey[key] = [queued]
        let attempts = LockedBox(0)
        transport.statusBodyHandler = { request in
            guard request.url?.path.contains("/follow-ups") == true else {
                return (200, #"{"messages":[],"hasMore":false}"#)
            }
            let attempt = attempts.withLock { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                firstStarted.continuation.yield(())
                for await _ in releaseFirst.stream { break }
                return (200, #"{"items":[{"id":"fu-stale","chat_jid":"web:w#agent:s","sender":"u1","sender_name":"Me","content":"queued item","timestamp":"2026-12-28T00:00:00Z","delivery_status":"queued","delivery_mode":"queue"}]}"#)
            }
            secondStarted.continuation.yield(true)
            return (200, #"{"items":[]}"#)
        }
        let firstFetch = Task { await Traces.loadFollowUps(for: key, store: store) }
        var firstIt = firstStarted.stream.makeAsyncIterator()
        try #require(await firstIt.next() != nil)

        // WS removes/releases the follow-up while the first REST GET is suspended.
        if useDeletion {
            SocketEventProjector(store: store).applyCommittedSocketEvent(
                .messageDeleted(chatJid: key, messageId: "fu-stale")
            )
        } else {
            let transition = FollowUpTransition(
                id: "fu-stale",
                deliveryStatus: "released",
                deliveryRunId: "run-1",
                deliveryUpdatedAt: "2026-12-28T00:00:01Z"
            )
            SocketEventProjector(store: store).applyCommittedSocketEvent(
                .followUpUpdate(chatJid: key, items: [], transition: transition)
            )
        }
        #expect(store.followUpsBySessionKey[key]?.isEmpty == true)

        // Second caller must issue a fresh GET instead of coalescing onto the suspended pre-WS GET.
        // A DispatchWorkItem bounds the wait deterministically without scheduler-dependent yield loops.
        let secondFetch = Task { await Traces.loadFollowUps(for: key, store: store) }
        let timeoutWork = DispatchWorkItem { secondStarted.continuation.yield(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(5), execute: timeoutWork)
        var secondIt = secondStarted.stream.makeAsyncIterator()
        let issuedFreshSecondGET = await secondIt.next() ?? false
        timeoutWork.cancel()
        releaseFirst.continuation.finish()
        await secondFetch.value
        await firstFetch.value
        #expect(issuedFreshSecondGET)
        #expect(attempts.value == 2)
        #expect(store.followUpsBySessionKey[key]?.isEmpty == true)
    }

    @Test func reconnectResyncFollowUpsRejectsStaleResponseAfterWebSocketRelease() async throws {
        defer { cleanUp() }
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
        }
        let queued = QueuedFollowUp(
            id: "fu-reconnect", chatJid: key, sender: "u1", senderName: "Me",
            content: "queued before reconnect", timestamp: "2026-12-28T00:00:00Z",
            deliveryStatus: "queued", deliveryMode: "queue"
        )
        store.followUpsBySessionKey[key] = [queued]
        transport.statusBodyHandler = { request in
            guard request.url?.path.contains("/follow-ups") == true else {
                return (200, #"{"messages":[],"hasMore":false}"#)
            }
            started.continuation.yield(())
            for await _ in release.stream { break }
            return (200, #"{"items":[{"id":"fu-reconnect","chat_jid":"web:w#agent:s","sender":"u1","sender_name":"Me","content":"queued before reconnect","timestamp":"2026-12-28T00:00:00Z","delivery_status":"queued","delivery_mode":"queue"}]}"#)
        }
        let executor = AppStoreSyncExecutor(store: store)
        let resyncTask = Task {
            await executor.resync(domains: [.followUps], visibleSessionKeys: [key], resumeID: UUID())
        }
        var it = started.stream.makeAsyncIterator()
        try #require(await it.next() != nil)

        SocketEventProjector(store: store).applyCommittedSocketEvent(
            .followUpUpdate(
                chatJid: key,
                items: [],
                transition: FollowUpTransition(id: "fu-reconnect", deliveryStatus: "released", deliveryRunId: "r1", deliveryUpdatedAt: "2026-12-28T00:00:02Z")
            )
        )
        #expect(store.followUpsBySessionKey[key]?.isEmpty == true)

        release.continuation.finish()
        await resyncTask.value
        #expect(store.followUpsBySessionKey[key]?.isEmpty == true)
    }

    @Test func sessionCloseClearsNonzeroLocalBadgeAndReplacementStoreBadgeSurvivesOldTeardown() async throws {
        defer { cleanUp() }
        let badge = RecordingInboxBadge()
        store.badgeAuthorization = badge
        store.pendingBadgeEnabled = true
        Inbox.updateLocalBadge(count: 3, store: store)
        await store.badgeUpdateTask?.value
        #expect(badge.counts == [3])

        await store.closeAccountSession(reason: .signOut()).value
        #expect(badge.counts == [3, 0])

        // Two distinct stores sharing one badge sink (mirrors AppEnvironment.replaceSession):
        // replacement store claims badge = 5 before old store's teardown finishes -> old teardown must NOT zero it.
        let replacementSuite = "hc-badge-replacement-\(UUID().uuidString)"
        let replacementDefaults = try #require(TestDefaults.suite(named: replacementSuite))
        defer { replacementDefaults.removePersistentDomain(forName: replacementSuite) }
        let replacement = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: replacementDefaults,
            cloudStore: InMemoryKeyValueCloudStore(), httpTransport: StubHTTPTransport(),
            autoRestore: false, enableWebSocket: false, enableMessageDiskCache: false, persistsSessionState: false
        )
        store.pendingBadgeEnabled = true
        Inbox.updateLocalBadge(count: 2, store: store)
        await store.badgeUpdateTask?.value
        let teardown = store.prepareForSessionClose(reason: .switchAccount)

        replacement.badgeAuthorization = badge
        replacement.pendingBadgeEnabled = true
        Inbox.updateLocalBadge(count: 5, store: replacement)
        await replacement.badgeUpdateTask?.value

        await teardown.disconnectSocket()
        #expect(badge.counts.last == 5)

        // Pre-existing OS badge (no local updateLocalBadge call yet) is still cleared on sign-out,
        // and a suspended teardown clear serializes BEFORE a replacement store's positive badge write.
        final class SuspendingBadge: PendingBadgeAuthorizing {
            var counts: [Int] = []
            let zeroStarted = AsyncStream.makeStream(of: Void.self)
            let releaseZero = AsyncStream.makeStream(of: Void.self)
            func requestBadgePermission() async throws -> Bool { true }
            func setCount(_ count: Int) async throws {
                if count == 0 {
                    zeroStarted.continuation.yield(())
                    for await _ in releaseZero.stream { break }
                }
                counts.append(count)
            }
        }
        let suspending = SuspendingBadge()
        defer {
            suspending.zeroStarted.continuation.finish()
            suspending.releaseZero.continuation.finish()
        }
        let priorSuite = "hc-badge-prior-\(UUID().uuidString)"
        let priorDefaults = try #require(TestDefaults.suite(named: priorSuite))
        defer { priorDefaults.removePersistentDomain(forName: priorSuite) }
        let priorStore = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: priorDefaults,
            cloudStore: InMemoryKeyValueCloudStore(), httpTransport: StubHTTPTransport(),
            autoRestore: false, enableWebSocket: false, enableMessageDiskCache: false, persistsSessionState: false
        )
        priorStore.badgeAuthorization = suspending
        let priorTeardown = priorStore.prepareForSessionClose(reason: .signOut())
        let teardownTask = Task { await priorTeardown.disconnectSocket() }
        let zeroArrived = AsyncStream.makeStream(of: Bool.self)
        let zeroWaiter = Task {
            var zeroIt = suspending.zeroStarted.stream.makeAsyncIterator()
            zeroArrived.continuation.yield(await zeroIt.next() != nil)
        }
        let zeroTimeout = DispatchWorkItem { zeroArrived.continuation.yield(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(5), execute: zeroTimeout)
        var zeroFlagIt = zeroArrived.stream.makeAsyncIterator()
        let didStartZero = await zeroFlagIt.next() ?? false
        zeroTimeout.cancel()
        zeroWaiter.cancel()
        zeroArrived.continuation.finish()
        try #require(didStartZero)

        // While priorStore's setCount(0) is suspended, enqueue B (2) and C (7) back-to-back:
        // B is superseded by C, yet C must still wait behind A's suspended setCount(0) (m16).
        replacement.badgeAuthorization = suspending
        replacement.pendingBadgeEnabled = true
        Inbox.updateLocalBadge(count: 2, store: replacement)
        Inbox.updateLocalBadge(count: 7, store: replacement)
        suspending.releaseZero.continuation.finish()
        await teardownTask.value
        await replacement.badgeUpdateTask?.value
        #expect(suspending.counts == [0, 7])
    }

    @Test func offlineHydrationDeltaAndLedgerReconciliationKeepPrefixedWorkItemReports() async {
        defer { cleanUp() }
        let reports = [
            ChatMessage(id: "local-rep-1", chatJid: key, sender: "w", senderName: "Worker",
                        content: "<work_report state=\"ready\"/>\nR1", timestamp: "2026-12-28T00:00:01Z",
                        isFromMe: false, sourceKind: "work_item_input", ingestSequence: 10),
            ChatMessage(id: "pending-rep-2", chatJid: key, sender: "w", senderName: "Worker",
                        content: "<work_report state=\"ready\"/>\nR2", timestamp: "2026-12-28T00:00:02Z",
                        isFromMe: false, sourceKind: "work_item_input", ingestSequence: 11),
            ChatMessage(id: "reply-rep-3", chatJid: key, sender: "w", senderName: "Worker",
                        content: "<work_report state=\"ready\"/>\nR3", timestamp: "2026-12-28T00:00:03Z",
                        isFromMe: false, sourceKind: "work_item_input", ingestSequence: 12),
        ]
        let ephemeral = ChatMessage(
            id: "local-user-ephemeral", chatJid: key, sender: "u", senderName: "Me",
            content: "sending", timestamp: "2026-12-28T00:00:04Z", isFromMe: false, ingestSequence: 13
        )
        await store.hydrateCachedMessagesAsync(for: key, loader: { _, _ in reports + [ephemeral] })
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["local-rep-1", "pending-rep-2", "reply-rep-3"])
        #expect(AppStoreSyncExecutor.deltaCursor(existing: reports + [ephemeral], hasPlaceholders: false) == 12)
        let merged = AppStoreSyncExecutor.mergeDelta(existing: reports + [ephemeral], delta: [])
        #expect(merged.map(\.id) == ["local-rep-1", "pending-rep-2", "reply-rep-3"])

        // Paginated latest-page ledger reconciliation preserves an older `reply-*` report outside the refreshed head.
        let headMsg = ChatMessage(
            id: "srv-head-1", chatJid: key, sender: "assistant", senderName: "Bot",
            content: "R3", timestamp: "2026-12-28T00:00:05Z", isFromMe: true, ingestSequence: 14
        )
        var ledger = ThreadStateLedger()
        let t1 = Date(timeIntervalSince1970: 1_767_000_000)
        let ticket = ledger.beginFetch(for: key, at: t1)
        let reconciled = ledger.reconcileSnapshot(
            prev: reports + [headMsg],
            snapshot: [reports[2], headMsg],
            requestedAt: t1,
            for: key,
            hasMore: true,
            ticket: ticket
        )
        #expect(reconciled.messages.map(\.id).contains("reply-rep-3"))
        // Even when `reply-rep-3` is strictly older than the refreshed head window, it is kept with overlapping history.
        let t2 = Date(timeIntervalSince1970: 1_767_000_010)
        let olderTicket = ledger.beginFetch(for: key, at: t2)
        let olderHead = ChatMessage(
            id: "srv-head-2", chatJid: key, sender: "assistant", senderName: "Bot",
            content: "newer", timestamp: "2026-12-28T00:00:06Z", isFromMe: true, ingestSequence: 15
        )
        let preserved = ledger.reconcileSnapshot(
            prev: [reports[2], headMsg],
            snapshot: [headMsg, olderHead],
            requestedAt: t2,
            for: key,
            hasMore: true,
            ticket: olderTicket
        )
        #expect(preserved.messages.map(\.id) == ["reply-rep-3", "srv-head-1", "srv-head-2"])
    }

    @Test func turnTraceUsesExplicitSessionKeyAcrossMultiWindowSelections() async throws {
        defer { cleanUp() }
        let keyA = "web:w#agent:a"
        let keyB = "web:w#agent:b"
        store.selectedWorkspaceJid = "web:w"
        store.selectedSessionId = "a"
        let requestedPaths = LockedBox<[String]>([])
        transport.statusBodyHandler = { request in
            let path = request.url?.path ?? ""
            requestedPaths.withLock { $0.append(path) }
            if path.contains("agent:b") {
                return (200, #"{"turn_id":"shared-turn","thinking":"trace-for-B"}"#)
            }
            return (200, #"{"turn_id":"shared-turn","thinking":"trace-for-A"}"#)
        }
        let msgA = ChatMessage(
            id: "m-a", chatJid: keyA, sender: "assistant", senderName: "Bot",
            content: "A", timestamp: "2026-12-28T00:00:00Z", isFromMe: true, turnId: "shared-turn", hasTrace: true
        )
        let msgB = ChatMessage(
            id: "m-b", chatJid: keyB, sender: "assistant", senderName: "Bot",
            content: "B", timestamp: "2026-12-28T00:00:00Z", isFromMe: true, turnId: "shared-turn", hasTrace: true
        )
        // Store's legacy selection is A, but window B explicitly loads trace for session B.
        await store.loadTurnTrace(for: msgB, sessionKey: keyB)
        #expect(store.turnTrace(for: msgB, sessionKey: keyB)?.thinking == "trace-for-B")
        #expect(store.turnTrace(for: msgA, sessionKey: keyA) == nil)
        // Explicit lookup under session A with a recycled B-addressed message must NOT fall back to B's cached trace (#10).
        #expect(store.turnTrace(for: msgB, sessionKey: keyA) == nil)
        #expect(requestedPaths.value.count == 1)
        #expect(requestedPaths.value.first?.contains("agent:b") == true)
    }

    @Test func failedFollowUpCancelDoesNotResurrectItemRemovedByWebSocket() async throws {
        defer { cleanUp() }
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
        }
        let queued = QueuedFollowUp(
            id: "fu-ws-gone", chatJid: key, sender: "u1", senderName: "Me",
            content: "queued item", timestamp: "2026-12-28T00:00:00Z",
            deliveryStatus: "queued", deliveryMode: "queue"
        )
        store.followUpsBySessionKey[key] = [queued]
        transport.statusBodyHandler = { request in
            if request.httpMethod == "POST" {
                started.continuation.yield(())
                for await _ in release.stream { break }
                return (500, #"{"error":"server error"}"#)
            }
            return (500, #"{"error":"reload failed"}"#)
        }
        let actionTask = Task { await Traces.actOnFollowUp(messageId: "fu-ws-gone", action: .cancel, sessionKey: key, store: store) }
        let arrived = AsyncStream.makeStream(of: Bool.self)
        let w = Task { var it = started.stream.makeAsyncIterator(); arrived.continuation.yield(await it.next() != nil) }
        let t = DispatchWorkItem { arrived.continuation.yield(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(5), execute: t)
        var ait = arrived.stream.makeAsyncIterator()
        let ok = await ait.next() ?? false
        t.cancel(); w.cancel(); arrived.continuation.finish()
        try #require(ok)

        SocketEventProjector(store: store).applyCommittedSocketEvent(.followUpUpdate(
            chatJid: key, items: [],
            transition: FollowUpTransition(id: "fu-ws-gone", deliveryStatus: "released", deliveryRunId: "r1", deliveryUpdatedAt: "2026-12-28T00:00:05Z")
        ))
        release.continuation.finish()
        let succeeded = await actionTask.value
        #expect(!succeeded)
        #expect(store.followUpsBySessionKey[key]?.isEmpty == true)

        // Unrelated historical message deletion must NOT suppress rollback of a failed follow-up cancel (#5).
        let started2 = AsyncStream.makeStream(of: Void.self)
        let release2 = AsyncStream.makeStream(of: Void.self)
        defer { started2.continuation.finish(); release2.continuation.finish() }
        store.followUpsBySessionKey[key] = [queued]
        transport.statusBodyHandler = { request in
            if request.httpMethod == "POST" {
                started2.continuation.yield(())
                for await _ in release2.stream { break }
                return (500, #"{"error":"server error"}"#)
            }
            return (500, #"{"error":"reload failed"}"#)
        }
        let action2 = Task { await Traces.actOnFollowUp(messageId: "fu-ws-gone", action: .cancel, sessionKey: key, store: store) }
        let arrived2 = AsyncStream.makeStream(of: Bool.self)
        let w2 = Task { var it = started2.stream.makeAsyncIterator(); arrived2.continuation.yield(await it.next() != nil) }
        let t2 = DispatchWorkItem { arrived2.continuation.yield(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(5), execute: t2)
        var ait2 = arrived2.stream.makeAsyncIterator()
        let ok2 = await ait2.next() ?? false
        t2.cancel(); w2.cancel(); arrived2.continuation.finish()
        try #require(ok2)
        // High-volume (300) unrelated `.messageDeleted` events during a pending cancel must NOT
        // suppress rollback when the cancel POST fails (#3).
        for idx in 0..<300 {
            SocketEventProjector(store: store).applyCommittedSocketEvent(.messageDeleted(chatJid: key, messageId: "unrelated-history-\(idx)"))
        }
        release2.continuation.finish()
        _ = await action2.value
        #expect(store.followUpsBySessionKey[key]?.map(\.id) == ["fu-ws-gone"])

        // Target message `.messageDeleted` while optimistic cancel emptied local queue MUST suppress rollback (#3).
        let started3 = AsyncStream.makeStream(of: Void.self)
        let release3 = AsyncStream.makeStream(of: Void.self)
        defer { started3.continuation.finish(); release3.continuation.finish() }
        store.followUpsBySessionKey[key] = [queued]
        transport.statusBodyHandler = { request in
            if request.httpMethod == "POST" {
                started3.continuation.yield(())
                for await _ in release3.stream { break }
                return (500, #"{"error":"server error"}"#)
            }
            return (500, #"{"error":"reload failed"}"#)
        }
        let action3 = Task { await Traces.actOnFollowUp(messageId: "fu-ws-gone", action: .cancel, sessionKey: key, store: store) }
        let arrived3 = AsyncStream.makeStream(of: Bool.self)
        let w3 = Task { var it = started3.stream.makeAsyncIterator(); arrived3.continuation.yield(await it.next() != nil) }
        let t3 = DispatchWorkItem { arrived3.continuation.yield(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(5), execute: t3)
        var ait3 = arrived3.stream.makeAsyncIterator()
        let ok3 = await ait3.next() ?? false
        t3.cancel(); w3.cancel(); arrived3.continuation.finish()
        try #require(ok3)
        // Queue is already empty optimistically, then WS confirms deletion of THIS exact item.
        #expect(store.followUpsBySessionKey[key]?.isEmpty == true)
        SocketEventProjector(store: store).applyCommittedSocketEvent(.messageDeleted(chatJid: key, messageId: "fu-ws-gone"))
        release3.continuation.finish()
        _ = await action3.value
        #expect(store.followUpsBySessionKey[key]?.isEmpty == true)

        // Session reset (`clearSession`) invalidates active follow-up action tokens (#3),
        // and superseded failed promotion clears local `"promoting"` overlay while keeping newer server content (#4).
        let clearTok = store.sharedData.threadLedger.beginFollowUpAction(for: key, messageId: "fu-ws-gone")
        store.sharedData.threadLedger.clearSession(key, at: Date())
        #expect(store.sharedData.threadLedger.endFollowUpAction(clearTok, for: key) == true)

        let started4 = AsyncStream.makeStream(of: Void.self)
        let release4 = AsyncStream.makeStream(of: Void.self)
        defer { started4.continuation.finish(); release4.continuation.finish() }
        store.followUpsBySessionKey[key] = [queued]
        transport.statusBodyHandler = { request in
            if request.httpMethod == "POST" {
                started4.continuation.yield(())
                for await _ in release4.stream { break }
                return (500, #"{"error":"steer failed"}"#)
            }
            return (500, #"{"error":"reload failed"}"#)
        }
        let promoteTask = Task { await Traces.actOnFollowUp(messageId: "fu-ws-gone", action: .steer, sessionKey: key, store: store) }
        let arrived4 = AsyncStream.makeStream(of: Bool.self)
        let w4 = Task { var it = started4.stream.makeAsyncIterator(); arrived4.continuation.yield(await it.next() != nil) }
        let t4 = DispatchWorkItem { arrived4.continuation.yield(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(5), execute: t4)
        var ait4 = arrived4.stream.makeAsyncIterator()
        let ok4 = await ait4.next() ?? false
        t4.cancel(); w4.cancel(); arrived4.continuation.finish()
        try #require(ok4)

        // Authoritative REST commit updates content with `deliveryMode: nil` while promotion is in flight
        // (`keepingAcceptedPromotions` stamps `"promoting"`). Even if another session's queue update runs
        // after the 10s visual mark expires, our rollback baseline survives until the POST finishes.
        let restTicket = store.sharedData.threadLedger.beginFollowUpFetch(for: key)
        let updatedQueued = QueuedFollowUp(
            id: "fu-ws-gone", chatJid: key, sender: "u1", senderName: "Me",
            content: "edited on server", timestamp: "2026-12-28T00:00:00Z",
            deliveryStatus: "queued", deliveryMode: nil
        )
        SocketEventProjector(store: store).applyFetchedFollowUps([updatedQueued], ticket: restTicket, for: key)
        #expect(store.followUpsBySessionKey[key]?.first?.deliveryStatus == "promoting")
        let pKey = AppStore.promotionKey(chatJid: key, messageId: "fu-ws-gone")
        store.sharedData.promotedFollowUpAt[pKey] = (Date().addingTimeInterval(-30), "steer")
        _ = store.keepingAcceptedPromotions([], chatJid: "web:other#agent:s")

        release4.continuation.finish()
        _ = await promoteTask.value
        #expect(store.followUpsBySessionKey[key]?.first?.content == "edited on server")
        #expect(store.followUpsBySessionKey[key]?.first?.deliveryStatus == "queued")
        #expect(store.followUpsBySessionKey[key]?.first?.deliveryMode == nil)

        // Server-confirmed `"promoting"` broadcast followed by HTTP timeout must NOT revert `"promoting"` to `"queued"` (#1).
        let started5 = AsyncStream.makeStream(of: Void.self)
        let release5 = AsyncStream.makeStream(of: Void.self)
        defer { started5.continuation.finish(); release5.continuation.finish() }
        store.followUpsBySessionKey[key] = [queued]
        transport.statusBodyHandler = { request in
            if request.httpMethod == "POST" {
                started5.continuation.yield(())
                for await _ in release5.stream { break }
                throw URLError(.timedOut)
            }
            return (500, #"{"error":"reload failed"}"#)
        }
        let promoteTask5 = Task { await Traces.actOnFollowUp(messageId: "fu-ws-gone", action: .steer, sessionKey: key, store: store) }
        let arrived5 = AsyncStream.makeStream(of: Bool.self)
        let w5 = Task { var it = started5.stream.makeAsyncIterator(); arrived5.continuation.yield(await it.next() != nil) }
        let t5 = DispatchWorkItem { arrived5.continuation.yield(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(5), execute: t5)
        var ait5 = arrived5.stream.makeAsyncIterator()
        let ok5 = await ait5.next() ?? false
        t5.cancel(); w5.cancel(); arrived5.continuation.finish()
        try #require(ok5)

        let serverConfirmedPromoting = QueuedFollowUp(
            id: "fu-ws-gone", chatJid: key, sender: "u1", senderName: "Me",
            content: "queued item", timestamp: "2026-12-28T00:00:00Z",
            deliveryStatus: "promoting", deliveryMode: "steer"
        )
        SocketEventProjector(store: store).applyCommittedSocketEvent(
            .followUpUpdate(chatJid: key, items: [serverConfirmedPromoting], transition: nil)
        )
        release5.continuation.finish()
        _ = await promoteTask5.value
        #expect(store.followUpsBySessionKey[key]?.first?.deliveryStatus == "promoting")
        #expect(store.followUpsBySessionKey[key]?.first?.deliveryMode == "steer")
    }

    @Test func inFlightTurnTraceCannotRepopulateRemovedAndRecreatedSession() async throws {
        defer { cleanUp() }
        let wsJid = "web:w"
        let sid = "recreated"
        let sessionKey = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer { started.continuation.finish(); release.continuation.finish() }
        transport.statusBodyHandler = { _ in
            started.continuation.yield(())
            for await _ in release.stream { break }
            return (200, #"{"turn_id":"t-old","thinking":"stale-previous-session-trace"}"#)
        }
        let msg = ChatMessage(
            id: "m1", chatJid: sessionKey, sender: "assistant", senderName: "Bot",
            content: "hi", timestamp: "2026-12-28T00:00:00Z", isFromMe: true, turnId: "t-old", hasTrace: true
        )
        let traceTask = Task { await store.loadTurnTrace(for: msg, sessionKey: sessionKey) }
        let arrived = AsyncStream.makeStream(of: Bool.self)
        let w = Task { var it = started.stream.makeAsyncIterator(); arrived.continuation.yield(await it.next() != nil) }
        let t = DispatchWorkItem { arrived.continuation.yield(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(5), execute: t)
        var ait = arrived.stream.makeAsyncIterator()
        let ok = await ait.next() ?? false
        t.cancel(); w.cancel(); arrived.continuation.finish()
        try #require(ok)

        // Second explicit caller joins the in-flight trace task; pre-seed failed key so we can
        // deterministically observe that `secondWaiter` entered the existing-task branch before removal (#6).
        let cacheKey = store.turnTraceCacheKey(chatJid: sessionKey, turnId: "t-old")
        store.turnTraceFailedKeys.insert(cacheKey)
        let secondWaiter = Task { await store.loadTurnTrace(for: msg, sessionKey: sessionKey) }
        for _ in 0..<2_000 where store.turnTraceFailedKeys.contains(cacheKey) {
            await Task.yield()
        }
        #expect(!store.turnTraceFailedKeys.contains(cacheKey))

        // Also seed optimistic model-selection rollback baseline and verify WS removal clears it (#2).
        store.sharedData.modelSelectionRollbackBySessionKey[sessionKey] = HCModelSelectionBaseline(
            selection: nil, summary: nil
        )

        let projector = SocketEventProjector(store: store)
        projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid, agentId: sid, status: "idle", resultSummary: "__removed__"
        )))
        #expect(store.sharedData.modelSelectionRollbackBySessionKey[sessionKey] == nil)
        projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid, agentId: sid, status: "running", name: "Fresh"
        )))
        release.continuation.finish()
        await traceTask.value
        await secondWaiter.value
        #expect(store.turnTrace(for: msg, sessionKey: sessionKey) == nil)
        #expect(!store.didFailTurnTrace(for: msg, sessionKey: sessionKey))
    }

    @Test func closedStoreCannotClaimBadgeOwnershipOverReplacement() async throws {
        defer { cleanUp() }
        let badge = RecordingInboxBadge()
        store.badgeAuthorization = badge
        store.pendingBadgeEnabled = true
        store.taskScope.cancelAll()
        #expect(!store.taskScope.isActive)
        let replacementSuite = "hc-badge-closed-\(UUID().uuidString)"
        let replacementDefaults = try #require(TestDefaults.suite(named: replacementSuite))
        defer { replacementDefaults.removePersistentDomain(forName: replacementSuite) }
        let replacement = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: replacementDefaults,
            cloudStore: InMemoryKeyValueCloudStore(), httpTransport: StubHTTPTransport(),
            autoRestore: false, enableWebSocket: false, enableMessageDiskCache: false, persistsSessionState: false
        )
        replacement.badgeAuthorization = badge
        replacement.pendingBadgeEnabled = true
        Inbox.updateLocalBadge(count: 4, store: replacement)
        // Late update on genuinely closed scope must NOT bump generation or suppress replacement write.
        Inbox.updateLocalBadge(count: 9, store: store)
        await replacement.badgeUpdateTask?.value
        #expect(badge.counts.last == 4)
    }
}
