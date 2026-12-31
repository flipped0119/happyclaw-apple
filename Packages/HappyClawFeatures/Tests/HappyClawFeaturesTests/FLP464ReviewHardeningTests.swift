import Foundation
import Testing
import HappyClawCore
import HappyClawKit
import HappyClawSession
@testable import HappyClawFeatures

private final class SlowFailingPinTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var startedCont: CheckedContinuation<Void, Never>?
    private var releaseCont: CheckedContinuation<Void, Never>?
    private var hasStarted = false
    private var isReleased = false

    func waitUntilStarted() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let already = lock.withLock { () -> Bool in
                if hasStarted { return true }
                startedCont = cont
                return false
            }
            if already { cont.resume() }
        }
    }

    func release() {
        let cont: CheckedContinuation<Void, Never>? = lock.withLock {
            isReleased = true
            let c = releaseCont
            releaseCont = nil
            return c
        }
        cont?.resume()
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let wakeStart: CheckedContinuation<Void, Never>? = lock.withLock {
            hasStarted = true
            let c = startedCont
            startedCont = nil
            return c
        }
        wakeStart?.resume()

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let already = lock.withLock { () -> Bool in
                if isReleased { return true }
                releaseCont = cont
                return false
            }
            if already { cont.resume() }
        }

        let url = request.url ?? URL(string: "https://example.test")!
        let response = HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!
        return (Data(#"{"error":"simulated pin failure"}"#.utf8), response)
    }
}

@Suite("FLP-464 Round 3 Review Hardening")
@MainActor
struct FLP464ReviewHardeningTests {
    private func makeIsolatedContext() throws -> (store: AppStore, account: AccountSession, defaults: UserDefaults, suiteName: String) {
        let suiteName = "io.happyclaw.flp464.r3.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.enterDemoMode()
        let account = AccountSession(transports: store.transports, store: store)
        return (store, account, defaults, suiteName)
    }

    @Test("Direct store.togglePinSession serializes with group moves so failed unpin never masks a new group")
    func directTogglePinSerializesWithMoveSessionToGroup() async throws {
        let ctx = try makeIsolatedContext()
        defer {
            _ = ctx.account.close(reason: .signOut())
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
        }
        let ws = try #require(ctx.store.workspaces.first)
        let pinned = SessionInfo(
            id: "s-pin-race",
            name: "Pinned Race",
            createdAt: "2026-12-31T10:00:00Z",
            lastActiveAt: "2026-12-31T10:05:00Z",
            pinnedAt: "2026-12-31T10:01:00Z"
        )
        ctx.store.sessionsByWorkspace[ws.jid] = [pinned]
        let prefs = ctx.account.workspaceSidebarPrefs
        let groupB = try #require(prefs.createCustomGroup(named: "目标组 B"))
        let runtimeKey = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: pinned.id)

        let transport = SlowFailingPinTransport()
        ctx.store.apiClient = HappyClawAPIClient(
            baseURL: URL(string: "https://example.test")!,
            sessionToken: "tok",
            transport: transport
        )

        // Start a direct unpin (as ChatFeatureView / QuickWorkspaceSwitcherSheet / WindowCommands do).
        let directUnpin = Task { @MainActor in
            await ctx.store.togglePinSession(workspaceJid: ws.jid, session: pinned)
        }
        await transport.waitUntilStarted()

        // Queue a group move while the direct unpin is still in flight; it must wait for the unpin to settle.
        let moveTask = Task { @MainActor in
            await SidebarCustomGroupCoordinator.moveSessionToGroup(
                workspaceJid: ws.jid,
                session: pinned,
                groupId: groupB.id,
                store: ctx.store,
                prefs: prefs
            )
        }
        for _ in 0..<5 { await Task.yield() }
        // Group B has not been applied prematurely while direct unpin is still running.
        #expect(prefs.customGroupId(forSessionKey: runtimeKey) == nil)

        // Release failing HTTP requests: both direct unpin and queued move's unpin fail cleanly.
        transport.release()
        await directUnpin.value
        let moveSucceeded = await moveTask.value
        #expect(moveSucceeded == false)
        // Session stays pinned and MUST NOT hold a hidden group mapping.
        #expect(ctx.store.sessionsByWorkspace[ws.jid]?.first?.isPinned == true)
        #expect(prefs.customGroupId(forSessionKey: runtimeKey) == nil)
    }

    @Test("Remote session removal fences in-flight pin rollback so deleted group metadata is never resurrected")
    func remoteRemovalInvalidatesInFlightPinRollback() async throws {
        let ctx = try makeIsolatedContext()
        defer {
            _ = ctx.account.close(reason: .signOut())
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
        }
        let ws = try #require(ctx.store.workspaces.first)
        let session = SessionInfo(
            id: "s-removed-mid-pin",
            name: "Removed Mid Pin",
            createdAt: "2026-12-31T10:00:00Z",
            lastActiveAt: "2026-12-31T10:05:00Z"
        )
        ctx.store.sessionsByWorkspace[ws.jid] = [session]
        let prefs = ctx.account.workspaceSidebarPrefs
        let group = try #require(prefs.createCustomGroup(named: "待删组"))
        let runtimeKey = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: session.id)
        prefs.assignSession(runtimeKey, toGroup: group.id)

        let transport = SlowFailingPinTransport()
        ctx.store.apiClient = HappyClawAPIClient(
            baseURL: URL(string: "https://example.test")!,
            sessionToken: "tok",
            transport: transport
        )

        let pinTask = Task { @MainActor in
            await SidebarCustomGroupCoordinator.togglePinSession(
                workspaceJid: ws.jid,
                session: session,
                store: ctx.store,
                prefs: prefs
            )
        }
        await transport.waitUntilStarted()

        // Remote client deletes the session while pinning is in flight.
        SessionPagingCoordinator.applyAgentStatus(
            store: ctx.store,
            event: AgentStatusEvent(workspaceJid: ws.jid, agentId: session.id, status: "idle", resultSummary: "__removed__")
        )
        #expect(prefs.customGroupId(forSessionKey: runtimeKey) == nil)

        transport.release()
        let result = await pinTask.value
        #expect(result == false)
        // Rollback must be fenced and never resurrect the deleted group mapping.
        #expect(prefs.customGroupId(forSessionKey: runtimeKey) == nil)
    }

    @Test("Failed pin on an archived grouped session restores group without clearing archive status")
    func failedPinPreservesArchiveStateOnGroupedSession() async throws {
        let ctx = try makeIsolatedContext()
        defer {
            _ = ctx.account.close(reason: .signOut())
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
        }
        let ws = try #require(ctx.store.workspaces.first)
        let session = SessionInfo(
            id: "s-archived-grouped",
            name: "Archived Grouped",
            createdAt: "2026-12-31T10:00:00Z",
            lastActiveAt: "2026-12-31T10:05:00Z"
        )
        ctx.store.sessionsByWorkspace[ws.jid] = [session]
        let prefs = ctx.account.workspaceSidebarPrefs
        let group = try #require(prefs.createCustomGroup(named: "归档前组"))
        let runtimeKey = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: session.id)
        prefs.assignSession(runtimeKey, toGroup: group.id)
        prefs.setSessionArchived(true, for: runtimeKey)
        #expect(prefs.isSessionArchived(runtimeKey))

        // Force pin failure (no apiClient -> unauthorized).
        ctx.store.apiClient = nil
        let ok = await SidebarCustomGroupCoordinator.togglePinSession(
            workspaceJid: ws.jid,
            session: session,
            store: ctx.store,
            prefs: prefs
        )
        #expect(ok == false)
        #expect(prefs.customGroupId(forSessionKey: runtimeKey) == group.id)
        #expect(prefs.isSessionArchived(runtimeKey) == true)
    }

    @Test("scheduleHydrateCachedMessages refreshes LRU recency on in-memory cache hits")
    func scheduleHydrateRefreshesLRUOnMemoryHit() throws {
        let ctx = try makeIsolatedContext()
        defer {
            _ = ctx.account.close(reason: .signOut())
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
            SessionCacheMemoryManager.reset(for: ctx.store.sharedData)
        }
        let shared = ctx.store.sharedData
        let keyA = "ws:lru#agent:a"
        let keyB = "ws:lru#agent:b"
        let keyC = "ws:lru#agent:c"
        let msg = { (id: String, key: String) in
            ChatMessage(id: id, chatJid: key, sender: "u", senderName: "U", content: id, timestamp: "2026-12-31T10:00:00Z", isFromMe: true)
        }
        shared.messagesBySessionKey = [
            keyA: [msg("mA", keyA)],
            keyB: [msg("mB", keyB)],
            keyC: [msg("mC", keyC)],
        ]
        _ = SessionCacheMemoryManager.recordMessageSessionAccess(keyA, in: shared, limit: 10, target: 8)
        _ = SessionCacheMemoryManager.recordMessageSessionAccess(keyB, in: shared, limit: 10, target: 8)
        _ = SessionCacheMemoryManager.recordMessageSessionAccess(keyC, in: shared, limit: 10, target: 8)

        // Reopening keyA hits memory cache in `scheduleHydrateCachedMessages` and must refresh its LRU position.
        _ = SessionMessageCacheCoordinator.scheduleHydrateCachedMessages(for: keyA, store: ctx.store)

        // Now trimming to limit 2 must evict keyB (oldest), keeping keyA and keyC.
        let evicted = SessionCacheMemoryManager.recordMessageSessionAccess(keyC, in: shared, limit: 2, target: 2)
        #expect(evicted == [keyB])
        #expect(shared.messagesBySessionKey[keyA] != nil)
        #expect(shared.messagesBySessionKey[keyB] == nil)
    }

    @Test("Evicted conversations never resurrect path-dropped or cleared messages from stale disk cache")
    func evictedConversationNeverResurrectsDeletedOrClearedMessages() async throws {
        let ctx = try makeIsolatedContext()
        defer {
            _ = ctx.account.close(reason: .signOut())
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
            SessionCacheMemoryManager.reset(for: ctx.store.sharedData)
        }
        let shared = ctx.store.sharedData
        let keyA = "ws:del#agent:path-dropped"
        let keyCleared = "ws:del#agent:cleared"
        let m1 = ChatMessage(id: "m-keep", chatJid: keyA, sender: "u", senderName: "U", content: "keep", timestamp: "2026-12-31T10:00:00Z", isFromMe: true)
        let mDel = ChatMessage(id: "m-deleted-remote", chatJid: keyA, sender: "u", senderName: "U", content: "gone", timestamp: "2026-12-31T10:00:01Z", isFromMe: true)

        // Authoritative snapshot drops `mDel` (recording it in `pathDropped`).
        let t1 = shared.threadLedger.beginFetch(for: keyA, at: Date())
        _ = shared.threadLedger.reconcileSnapshot(prev: [m1, mDel], snapshot: [m1], requestedAt: Date(), for: keyA, ticket: t1)
        shared.threadLedger.clearSession(keyCleared, at: Date())
        shared.messagesBySessionKey = [keyA: [m1], keyCleared: []]

        // Memory warning evicts non-empty `keyA`, keeps cleared `keyCleared` protected.
        let dropped = SessionCacheMemoryManager.purgeRefetchableCaches(in: shared)
        #expect(dropped == [keyA])
        #expect(shared.messagesBySessionKey[keyCleared] == [])

        // Stale disk cache containing `[m1, mDel]` must NOT resurrect `mDel`.
        await SessionMessageCacheCoordinator.hydrateCachedMessagesAsync(
            for: keyA,
            tailLoader: { _, _ in [m1, mDel] },
            loader: { _, _ in [m1, mDel] },
            store: ctx.store
        )
        #expect(ctx.store.messagesBySessionKey[keyA]?.map(\.id) == ["m-keep"])

        // Even if `markMemoryEvicted` is invoked directly on a cleared session, stale disk cache stays blocked.
        shared.threadLedger.markMemoryEvicted(keyCleared)
        shared.messagesBySessionKey.removeValue(forKey: keyCleared)
        await SessionMessageCacheCoordinator.hydrateCachedMessagesAsync(
            for: keyCleared,
            tailLoader: { _, _ in [m1] },
            loader: { _, _ in [m1] },
            store: ctx.store
        )
        #expect(ctx.store.messagesBySessionKey[keyCleared] == nil)
    }

    @Test("Queued sidebar mutations abort when account identity changes before execution")
    func queuedSidebarMutationFencedAgainstAccountIdentityChange() async throws {
        let ctx = try makeIsolatedContext()
        defer {
            _ = ctx.account.close(reason: .signOut())
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
        }
        let ws = try #require(ctx.store.workspaces.first)
        let session = SessionInfo(
            id: "s-acct-switch",
            name: "Account Switch",
            createdAt: "2026-12-31T10:00:00Z",
            lastActiveAt: "2026-12-31T10:05:00Z"
        )
        ctx.store.sessionsByWorkspace[ws.jid] = [session]
        let prefs = ctx.account.workspaceSidebarPrefs
        let groupA = try #require(prefs.createCustomGroup(named: "账号 A 分组"))
        let runtimeKey = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: session.id)
        prefs.assignSession(runtimeKey, toGroup: groupA.id)

        let transport = SlowFailingPinTransport()
        ctx.store.apiClient = HappyClawAPIClient(
            baseURL: URL(string: "https://example.test")!,
            sessionToken: "tok",
            transport: transport
        )

        let pinTask = Task { @MainActor in
            await SidebarCustomGroupCoordinator.togglePinSession(
                workspaceJid: ws.jid, session: session, store: ctx.store, prefs: prefs
            )
        }
        await transport.waitUntilStarted()

        // Queue a follow-up move while pin is in flight, then switch account identity on `prefs`.
        let queuedMove = Task { @MainActor in
            await SidebarCustomGroupCoordinator.moveSessionToGroup(
                workspaceJid: ws.jid, session: session, groupId: groupA.id, store: ctx.store, prefs: prefs
            )
        }
        for _ in 0..<5 { await Task.yield() }

        prefs.resetForAccountUserChange(previousUserId: "user-a", newUserId: "user-b")
        let groupB = try #require(prefs.createCustomGroup(named: "账号 B 分组"))
        #expect(prefs.customGroupId(forSessionKey: runtimeKey) == nil)

        transport.release()
        #expect(await pinTask.value == false)
        #expect(await queuedMove.value == false)
        // Neither rollback nor queued move may touch the new account's prefs.
        #expect(prefs.customGroupId(forSessionKey: runtimeKey) == nil)
        #expect(prefs.customGroups.map(\.id) == [groupB.id])
    }

    @Test("Post-eviction live delta message does not overwrite full on-disk history cache")
    func postEvictionDeltaDoesNotOverwriteFullDiskCache() throws {
        let suiteName = "io.happyclaw.flp464.evict-disk.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-flp464-evict-disk-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: cacheDir)
        }
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        store.activateOwnershipNamespace("https://example.test::alice")
        let key = "ws:disk#agent:s1"
        let fullHistory = (1...5).map { idx in
            ChatMessage(id: "m-\(idx)", chatJid: key, sender: "u", senderName: "U", content: "msg-\(idx)", timestamp: "2026-12-31T10:00:0\(idx)Z", isFromMe: true)
        }
        store.messagesBySessionKey[key] = fullHistory
        SessionMessageCacheCoordinator.persistCachedMessages(for: key, store: store)
        HCStateCache.flush()

        // Evict from memory (sets `evictedIncompleteHistory = true`).
        _ = SessionCacheMemoryManager.purgeRefetchableCaches(in: store.sharedData)
        #expect(store.messagesBySessionKey[key] == nil)
        #expect(store.sharedData.threadLedger.isAwaitingFullHistoryAfterEviction(for: key))

        // A single live WS delta arrives while evicted; persisting must NOT clobber the 5-message disk cache.
        let delta = ChatMessage(id: "m-6", chatJid: key, sender: "assistant", senderName: "Bot", content: "delta", timestamp: "2026-12-31T10:01:00Z", isFromMe: true)
        store.sharedData.threadLedger.markLiveWrite(delta, for: key)
        store.messagesBySessionKey[key] = [delta]
        SessionMessageCacheCoordinator.persistCachedMessages(for: key, store: store)
        HCStateCache.flush()

        let cacheKey = SessionMessageCacheCoordinator.sessionMessagesCacheKey(for: key, store: store)
        let persisted = HCStateCache.load(cacheKey, as: [ChatMessage].self, in: store.stateCacheDirectory)
        #expect(persisted?.map(\.id) == ["m-1", "m-2", "m-3", "m-4", "m-5"])

        // A `.messageDeleted` arriving while evicted+delta-only must still prune the deleted ID from disk.
        SocketEventProjector(store: store).applyCommittedSocketEvent(.messageDeleted(chatJid: key, messageId: "m-2"))
        HCStateCache.flush()
        let afterDelete = HCStateCache.load(cacheKey, as: [ChatMessage].self, in: store.stateCacheDirectory)
        #expect(afterDelete?.map(\.id) == ["m-1", "m-3", "m-4", "m-5"])
        let tailAfterDelete = HCStateCache.loadTail(cacheKey, as: [ChatMessage].self, in: store.stateCacheDirectory)
        #expect(tailAfterDelete?.map(\.id) == ["m-1", "m-3", "m-4", "m-5"])
        SessionCacheMemoryManager.reset(for: store.sharedData)
    }

    @Test("Live message arriving during Stage 1 tail warmup does not overwrite full on-disk history snapshot")
    func liveMessageDuringTailWarmupDoesNotOverwriteFullDiskSnapshot() async throws {
        let suiteName = "io.happyclaw.flp464.tail-persist.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-flp464-tail-persist-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: cacheDir)
        }
        let store = AppStore(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: cacheDir,
            autoRestore: false,
            enableWebSocket: false
        )
        store.activateOwnershipNamespace("https://example.test::bob")
        let key = "ws:tail-guard#agent:s1"
        let fullHistory = (1...5).map { idx in
            ChatMessage(id: "m-\(idx)", chatJid: key, sender: "u", senderName: "U", content: "msg-\(idx)", timestamp: "2026-12-31T10:00:0\(idx)Z", isFromMe: true)
        }
        let tailOnly = [fullHistory[4]]
        let cacheKey = SessionMessageCacheCoordinator.sessionMessagesCacheKey(for: key, store: store)
        HCStateCache.saveIfChanged(cacheKey, value: fullHistory, in: store.stateCacheDirectory)
        HCStateCache.saveTailIfChanged(cacheKey, value: tailOnly, in: store.stateCacheDirectory)
        HCStateCache.flush()

        let stage2Gate = SlowFailingPinTransport()
        let hydrateTask = Task { @MainActor in
            await SessionMessageCacheCoordinator.hydrateCachedMessagesAsync(
                for: key,
                tailLoader: { _, _ in tailOnly },
                loader: { _, _ in
                    _ = try? await stage2Gate.send(URLRequest(url: URL(string: "https://example.test")!))
                    return fullHistory
                },
                store: store
            )
        }
        await stage2Gate.waitUntilStarted()
        // Stage 1 tail painted, Stage 2 still blocked.
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["m-5"])
        #expect(store.sharedData.threadLedger.isAwaitingFullHistoryAfterEviction(for: key))

        // Live message arrives during tail warmup and tries to persist: full 5-message disk cache must stay intact.
        let live = ChatMessage(id: "m-6", chatJid: key, sender: "assistant", senderName: "Bot", content: "live", timestamp: "2026-12-31T10:01:00Z", isFromMe: true)
        store.sharedData.threadLedger.markLiveWrite(live, for: key)
        store.messagesBySessionKey[key] = [fullHistory[4], live]
        SessionMessageCacheCoordinator.persistCachedMessages(for: key, store: store)
        HCStateCache.flush()

        let persisted = HCStateCache.load(cacheKey, as: [ChatMessage].self, in: store.stateCacheDirectory)
        #expect(persisted?.map(\.id) == ["m-1", "m-2", "m-3", "m-4", "m-5"])

        stage2Gate.release()
        await hydrateTask.value
        SessionCacheMemoryManager.reset(for: store.sharedData)
    }

    @Test("AppStore.deleteSession enforces custom-group delete protection across all entry points")
    func storeDeleteSessionBlocksUnarchivedCustomGroupedSession() async throws {
        let ctx = try makeIsolatedContext()
        defer {
            _ = ctx.account.close(reason: .signOut())
            ctx.defaults.removePersistentDomain(forName: ctx.suiteName)
        }
        let ws = try #require(ctx.store.workspaces.first)
        let session = SessionInfo(
            id: "s-protected-delete",
            name: "Protected Delete",
            createdAt: "2026-12-31T10:00:00Z",
            lastActiveAt: "2026-12-31T10:05:00Z"
        )
        ctx.store.sessionsByWorkspace[ws.jid] = [session]
        let prefs = ctx.account.workspaceSidebarPrefs
        let group = try #require(prefs.createCustomGroup(named: "受保护组"))
        let runtimeKey = SessionAddress.runtimeJid(workspaceJid: ws.jid, sessionId: session.id)
        prefs.assignSession(runtimeKey, toGroup: group.id)

        // Direct store.deleteSession must refuse to delete and preserve group metadata.
        await ctx.store.deleteSession(workspaceJid: ws.jid, sessionId: session.id)
        #expect(ctx.store.sessionsByWorkspace[ws.jid]?.contains(where: { $0.id == session.id }) == true)
        #expect(prefs.customGroupId(forSessionKey: runtimeKey) == group.id)
        #expect(ctx.store.platformToast?.contains("受保护组") == true)
    }
}
