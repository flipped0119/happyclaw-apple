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
}
