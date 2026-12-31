import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

extension SocketEventProjectorTests {
    @Test func offWindowAgentStatusInsertsDoNotCorruptPaginationOffset() async throws {
        let wsJid = "web:main"
        let requestedOffsets = LockedBox<[Int]>([])
        let allServerSessions: [SessionInfo] = (0..<60).map { idx in
            SessionInfo(
                id: String(format: "s-%02d", idx),
                name: "Session \(idx)",
                kind: "conversation",
                status: "idle",
                createdAt: String(format: "2026-12-28T00:%02d:00Z", 59 - idx)
            )
        }
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            let components = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)
            let offset = Int(components?.queryItems?.first(where: { $0.name == "offset" })?.value ?? "0") ?? 0
            let limit = Int(components?.queryItems?.first(where: { $0.name == "limit" })?.value ?? "50") ?? 50
            requestedOffsets.withLock { $0.append(offset) }
            let slice = Array(allServerSessions.dropFirst(offset).prefix(limit))
            let hasMore = offset + slice.count < allServerSessions.count
            let encoder = JSONEncoder()
            struct Page: Encodable {
                let agents: [SessionInfo]
                let total: Int
                let hasMore: Bool
            }
            let data = try encoder.encode(Page(agents: slice, total: allServerSessions.count, hasMore: hasMore))
            return (200, String(decoding: data, as: UTF8.self))
        }
        let store = try makeStore(transport: transport)
        store.apiClient = HappyClawAPIClient(
            baseURL: try #require(URL(string: "https://claw.example")),
            sessionToken: "tok",
            transport: transport
        )
        let projector = SocketEventProjector(store: store)

        // Load initial 50 server rows (s-00..s-49), 10 remaining (s-50..s-59).
        SessionPagingCoordinator.applySessionWindow(
            store: store,
            workspaceJid: wsJid,
            sessions: Array(allServerSessions.prefix(50)),
            state: SessionPageState(total: 60, hasMore: true)
        )
        // Inject 3 off-window WS agent_status rows before paging.
        for idx in [55, 57, 59] {
            projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
                workspaceJid: wsJid,
                agentId: String(format: "s-%02d", idx),
                status: "running",
                name: "Live \(idx)",
                sourceKindPatch: .set("work_item")
            )))
        }
        #expect(SessionPagingCoordinator.confirmedServerSessionCount(store: store, in: wsJid) == 50)
        #expect(store.unloadedSessionCount(in: wsJid) == 10)

        let outcome = await store.loadMoreSessions(workspaceJid: wsJid)
        #expect(outcome == .loaded)
        #expect(requestedOffsets.value == [48])
        let loadedIds = Set(store.sessionsByWorkspace[wsJid]?.map(\.id) ?? [])
        #expect(loadedIds.contains("s-50"))
        #expect(loadedIds.count == 60)
        #expect(!store.hasMoreSessions(in: wsJid))

        // Clean terminal load-more must keep an unconfirmed WS-only `"main"` row in `liveOnlySessionIds` (#6).
        SessionPagingCoordinator.applySessionWindow(
            store: store,
            workspaceJid: wsJid,
            sessions: Array(allServerSessions.prefix(50)),
            state: SessionPageState(total: 60, hasMore: true)
        )
        projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid, agentId: "main", status: "running", name: "UnconfirmedMain"
        )))
        #expect(store.sessionPaging.liveOnlySessionIds[wsJid]?.contains("main") == true)
        let secondOutcome = await store.loadMoreSessions(workspaceJid: wsJid)
        #expect(secondOutcome == .loaded)
        #expect(!store.hasMoreSessions(in: wsJid))
        #expect(SessionPagingCoordinator.confirmedServerSessionCount(store: store, in: wsJid) == 60)
        #expect(store.sessionPaging.liveOnlySessionIds[wsJid]?.contains("main") == true)
        let monitorDefaults = MonitorStatusPresentation.defaultSessionIdByWorkspace(
            sessionsByWorkspace: store.sessionsByWorkspace,
            liveOnlySessionIdsByWorkspace: store.sessionPaging.liveOnlySessionIds,
            isServerListConfirmedComplete: { SessionPagingCoordinator.hasConfirmedCompleteSessionList(store: store, in: $0) }
        )
        #expect(monitorDefaults[wsJid] == nil)
    }

    @Test func staleRefreshReplaysNewerAgentStatusMutations() async throws {
        let wsJid = "web:main"
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
        }
        let staleServerSessions = [
            SessionInfo(id: "removed-one", name: "Old", kind: "conversation", status: "idle", createdAt: "2026-12-28T00:01:00Z"),
            SessionInfo(id: "running-one", name: "IdleOnServer", kind: "conversation", status: "idle", createdAt: "2026-12-28T00:02:00Z"),
            SessionInfo(id: "cleared-one", name: "WorkerOld", kind: "conversation", status: "idle", createdAt: "2026-12-28T00:03:00Z", sourceKind: "work_item"),
        ]
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in
            started.continuation.yield(())
            for await _ in release.stream { break }
            struct Page: Encodable {
                let agents: [SessionInfo]
                let total: Int
                let hasMore: Bool
            }
            let data = try JSONEncoder().encode(Page(agents: staleServerSessions, total: staleServerSessions.count, hasMore: false))
            return (200, String(decoding: data, as: UTF8.self))
        }
        let store = try makeStore(transport: transport)
        store.apiClient = HappyClawAPIClient(
            baseURL: try #require(URL(string: "https://claw.example")),
            sessionToken: "tok",
            transport: transport
        )
        store.sessionsByWorkspace[wsJid] = staleServerSessions
        let projector = SocketEventProjector(store: store)

        let refreshTask = Task { await store.refreshSessions(workspaceJid: wsJid) }
        var iterator = started.stream.makeAsyncIterator()
        try #require(await iterator.next() != nil)

        // Deliver newer WS mutations while REST refresh is suspended, including a >256 event burst.
        projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid, agentId: "removed-one", status: "idle", resultSummary: "__removed__"
        )))
        projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid, agentId: "running-one", status: "running"
        )))
        projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid, agentId: "cleared-one", status: "idle", sourceKindPatch: .clear
        )))
        projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid, agentId: "fresh-worker", status: "running", name: "Fresh", sourceKindPatch: .set("work_item")
        )))
        for idx in 0..<280 {
            projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
                workspaceJid: wsJid, agentId: "running-one", status: idx % 2 == 0 ? "idle" : "running"
            )))
        }

        release.continuation.finish()
        await refreshTask.value

        let byId = Dictionary(
            (store.sessionsByWorkspace[wsJid] ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        #expect(byId["removed-one"] == nil)
        #expect(byId["running-one"]?.status == "running")
        #expect(byId["cleared-one"]?.sourceKind == nil)
        #expect(byId["fresh-worker"]?.sourceKind == "work_item")
    }

    @Test func cachedGroupsResponseIsInvalidatedByAgentStatusRemoval() async throws {
        let wsJid = "web:main"
        let requestCount = LockedBox(0)
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            guard request.url?.path == "/api/groups" else {
                return (200, #"{"messages":[],"hasMore":false,"items":[]}"#)
            }
            let attempt = requestCount.withLock { count -> Int in
                count += 1
                return count
            }
            if attempt == 1 {
                return (200, """
                {"groups":{"web:main":{"name":"Main","folder":"main","is_home":true}},
                 "sessions_by_group":{"web:main":[
                   {"id":"main","name":"Main","kind":"conversation","status":"idle","created_at":"2026-12-28T00:00:00Z"},
                   {"id":"victim","name":"Victim","kind":"conversation","status":"idle","created_at":"2026-12-28T00:01:00Z"}
                 ]}}
                """)
            }
            return (200, """
            {"groups":{"web:main":{"name":"Main","folder":"main","is_home":true}},
             "sessions_by_group":{"web:main":[
               {"id":"main","name":"Main","kind":"conversation","status":"idle","created_at":"2026-12-28T00:00:00Z"}
             ]}}
            """)
        }
        let store = try makeStore(transport: transport)
        store.apiClient = HappyClawAPIClient(
            baseURL: try #require(URL(string: "https://claw.example")),
            sessionToken: "tok",
            transport: transport,
            enableResponseCache: true
        )
        await store.refreshWorkspaces()
        #expect(requestCount.value == 1)
        #expect(store.sessionsByWorkspace[wsJid]?.contains(where: { $0.id == "victim" }) == true)

        // WS removes `victim` within the 3-second `/api/groups` cache TTL.
        SocketEventProjector(store: store).applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid, agentId: "victim", status: "idle", resultSummary: "__removed__"
        )))
        #expect(store.sessionsByWorkspace[wsJid]?.contains(where: { $0.id == "victim" }) == false)

        // Subsequent refresh within TTL must bypass the invalidated cache and not resurrect `victim`.
        await store.refreshWorkspaces()
        #expect(requestCount.value == 2)
        #expect(store.sessionsByWorkspace[wsJid]?.contains(where: { $0.id == "victim" }) == false)
    }

    @Test func removalFollowedByRecreationReplaysAsFreshIdentityAndPrunesOverlay() async throws {
        let wsJid = "web:main"
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
        }
        let staleServer = [
            SessionInfo(id: "reborn", name: "OldWorker", kind: "spawn", status: "idle",
                        createdAt: "2026-12-27T00:00:00Z", sourceKind: "work_item"),
        ]
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in
            started.continuation.yield(())
            for await _ in release.stream { break }
            struct Page: Encodable { let agents: [SessionInfo]; let total: Int; let hasMore: Bool }
            let data = try JSONEncoder().encode(Page(agents: staleServer, total: 1, hasMore: false))
            return (200, String(decoding: data, as: UTF8.self))
        }
        let fixedDate = Date(timeIntervalSince1970: 1_767_000_000)
        let store = try makeStore(transport: transport, now: { fixedDate })
        store.apiClient = HappyClawAPIClient(
            baseURL: try #require(URL(string: "https://claw.example")),
            sessionToken: "tok",
            transport: transport
        )
        store.sessionsByWorkspace[wsJid] = staleServer
        let projector = SocketEventProjector(store: store)

        let refreshTask = Task { await store.refreshSessions(workspaceJid: wsJid) }
        var it = started.stream.makeAsyncIterator()
        try #require(await it.next() != nil)

        // 1. Update pre-removal metadata, 2. Remove, 3. Recreate same ID with sparse status event.
        projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid, agentId: "reborn", status: "running", name: "PreRemovalName", sourceKindPatch: .set("work_item")
        )))
        projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid, agentId: "reborn", status: "idle", resultSummary: "__removed__"
        )))
        projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid, agentId: "reborn", status: "running"
        )))

        release.continuation.finish()
        await refreshTask.value

        let reborn = try #require(store.sessionsByWorkspace[wsJid]?.first(where: { $0.id == "reborn" }))
        #expect(reborn.status == "running")
        #expect(reborn.name == "reborn")
        #expect(reborn.kind == "conversation")
        #expect(reborn.sourceKind == nil)
        #expect(reborn.createdAt == HCISO8601.plain.string(from: fixedDate))
        // Overlay is pruned empty once the active fetch completes.
        #expect(store.sessionPaging.agentStatusOverlay[wsJid] == nil)

        // m22: An in-flight pin mutation started before WS remove+recreate cannot mutate the replacement session.
        let pinStarted = AsyncStream.makeStream(of: Void.self)
        let pinRelease = AsyncStream.makeStream(of: Void.self)
        defer {
            pinStarted.continuation.finish()
            pinRelease.continuation.finish()
        }
        transport.statusBodyHandler = { _ in
            pinStarted.continuation.yield(())
            for await _ in pinRelease.stream { break }
            return (200, #"{"pinned_at":"2026-12-28T02:00:00Z"}"#)
        }
        let pinTask = Task { await store.togglePinSession(workspaceJid: wsJid, session: reborn) }
        try #require(await awaitBounded(pinStarted.stream))
        projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid, agentId: "reborn", status: "idle", resultSummary: "__removed__"
        )))
        projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid, agentId: "reborn", status: "running", name: "Replacement"
        )))
        pinRelease.continuation.finish()
        await pinTask.value
        let replacement = try #require(store.sessionsByWorkspace[wsJid]?.first(where: { $0.id == "reborn" }))
        #expect(!replacement.isPinned)
    }

    @Test func failedPinRollbackPreservesConcurrentWebSocketUpdatesAndRemovals() async throws {
        let wsJid = "web:main"
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
        }
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in
            started.continuation.yield(())
            for await _ in release.stream { break }
            return (500, #"{"error":"pin failed"}"#)
        }
        let store = try makeStore(transport: transport)
        store.apiClient = HappyClawAPIClient(
            baseURL: try #require(URL(string: "https://claw.example")),
            sessionToken: "tok",
            transport: transport
        )
        let sessionA = SessionInfo(id: "a", name: "A", kind: "conversation", status: "idle", createdAt: "2026-12-28T00:03:00Z")
        let sessionB = SessionInfo(id: "b", name: "B", kind: "conversation", status: "idle", createdAt: "2026-12-28T00:02:00Z")
        let sessionC = SessionInfo(id: "c", name: "C", kind: "conversation", status: "idle", createdAt: "2026-12-28T00:01:00Z")
        store.sessionsByWorkspace[wsJid] = [sessionA, sessionB, sessionC]

        let pinTask = Task { await store.togglePinSession(workspaceJid: wsJid, session: sessionA) }
        var it = started.stream.makeAsyncIterator()
        try #require(await it.next() != nil)

        let projector = SocketEventProjector(store: store)
        projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid, agentId: "b", status: "idle", resultSummary: "__removed__"
        )))
        projector.applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid, agentId: "c", status: "running"
        )))

        release.continuation.finish()
        await pinTask.value

        let byId = Dictionary(
            (store.sessionsByWorkspace[wsJid] ?? []).map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        #expect(byId["a"]?.isPinned == false)
        #expect(byId["b"] == nil)
        #expect(byId["c"]?.status == "running")
    }

    private func awaitBounded(_ stream: AsyncStream<Void>, timeoutSeconds: Int = 5) async -> Bool {
        let result = AsyncStream.makeStream(of: Bool.self)
        let waiter = Task {
            var it = stream.makeAsyncIterator()
            result.continuation.yield(await it.next() != nil)
        }
        let timeout = DispatchWorkItem { result.continuation.yield(false) }
        DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(timeoutSeconds), execute: timeout)
        var outIt = result.stream.makeAsyncIterator()
        let arrived = await outIt.next() ?? false
        timeout.cancel()
        waiter.cancel()
        result.continuation.finish()
        return arrived
    }

    @Test func overlappingHeadRefreshesRejectOlderStaleCompletion() async throws {
        let wsJid = "web:main"
        let firstStarted = AsyncStream.makeStream(of: Void.self)
        let releaseFirst = AsyncStream.makeStream(of: Void.self)
        defer {
            firstStarted.continuation.finish()
            releaseFirst.continuation.finish()
        }
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            let path = request.url?.path ?? ""
            if path == "/api/groups" {
                firstStarted.continuation.yield(())
                for await _ in releaseFirst.stream { break }
                return (200, """
                {"groups":{"web:main":{"name":"Main","folder":"main","is_home":true}},
                 "sessions_by_group":{"web:main":[
                   {"id":"s-old","name":"Stale Bundled","kind":"conversation","status":"idle","created_at":"2026-12-28T00:00:00Z"}
                 ]}}
                """)
            }
            if path.hasSuffix("/agents") {
                return (200, """
                {"agents":[
                  {"id":"s-new","name":"Fresh Individual","kind":"conversation","status":"running","created_at":"2026-12-28T00:05:00Z"}
                ],"total":1,"hasMore":false}
                """)
            }
            return (200, #"{"messages":[],"hasMore":false,"items":[]}"#)
        }
        let store = try makeStore(transport: transport)
        store.apiClient = HappyClawAPIClient(
            baseURL: try #require(URL(string: "https://claw.example")),
            sessionToken: "tok",
            transport: transport
        )

        // Start bundled refresh A first and suspend it.
        let bundledRefresh = Task { await store.refreshWorkspaces() }
        try #require(await awaitBounded(firstStarted.stream))

        // Start and finish newer individual refresh B while A is still suspended.
        await store.refreshSessions(workspaceJid: wsJid)
        #expect(store.sessionsByWorkspace[wsJid]?.map(\.id) == ["s-new"])

        // Release older bundled refresh A: its stale snapshot must NOT overwrite B.
        releaseFirst.continuation.finish()
        await bundledRefresh.value
        #expect(store.sessionsByWorkspace[wsJid]?.map(\.id) == ["s-new"])
    }

    @Test func reconnectPersistsReconciledSessionsDeletesRemovedRowsAndAvoidsRevivingDeletedPin() async throws {
        let wsJid = "web:main"
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
        }
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            guard request.url?.path == "/api/groups" else {
                return (200, #"{"messages":[],"hasMore":false,"items":[]}"#)
            }
            started.continuation.yield(())
            for await _ in release.stream { break }
            return (200, """
            {"groups":{"web:main":{"name":"Main","folder":"main","is_home":true}},
             "sessions_by_group":{"web:main":[
               {"id":"removed-worker","name":"Gone","kind":"conversation","status":"idle","created_at":"2026-12-28T00:01:00Z","pinned_at":"2026-12-28T00:05:00Z","source_kind":"work_item"},
               {"id":"cleared-worker","name":"Cleared","kind":"conversation","status":"idle","created_at":"2026-12-28T00:02:00Z","source_kind":"work_item"}
             ]}}
            """)
        }
        let store = try makeStore(transport: transport)
        store.apiClient = HappyClawAPIClient(
            baseURL: try #require(URL(string: "https://claw.example")),
            sessionToken: "tok",
            transport: transport
        )
        let identity = try AccountIdentityKey(serverURL: "https://claw.example", userId: "u1")
        let localStore = try LocalStore.openInMemory(account: identity)
        defer { try? localStore.close() }
        let router = store.activeEventRouter
        router.bind(localStore: localStore)
        try await router.commitWorkspacesAndSessions(
            workspaces: [WorkspaceGroup(jid: wsJid, name: "Main", folder: "main", isHome: true)],
            sessions: [
                LocalSessionRow(
                    workspaceJid: wsJid,
                    session: SessionInfo(id: "removed-worker", name: "Gone", kind: "conversation", status: "idle", createdAt: "2026-12-28T00:01:00Z", sourceKind: "work_item"),
                    updatedAt: Date()
                ),
            ]
        )

        let executor = AppStoreSyncExecutor(store: store)
        let resyncTask = Task {
            await executor.resync(domains: [.workspaces, .sessions], visibleSessionKeys: [key], resumeID: UUID())
        }
        try #require(await awaitBounded(started.stream))

        // Route removal and sourceKind clear through the actual EventRouter while reconnect is suspended.
        let removeEvent = AgentStatusEvent(
            workspaceJid: wsJid, agentId: "removed-worker", status: "idle", resultSummary: "__removed__"
        )
        let clearEvent = AgentStatusEvent(
            workspaceJid: wsJid, agentId: "cleared-worker", status: "idle", sourceKindPatch: .clear
        )
        _ = try await router.route(frame: SequencedSocketFrame(event: .agentStatus(removeEvent)))
        _ = try await router.route(frame: SequencedSocketFrame(event: .agentStatus(clearEvent)))

        release.continuation.finish()
        await resyncTask.value
        await router.drainPendingWrites()

        let persisted = try await localStore.reader.fetchSessions()
        let persistedById = Dictionary(persisted.map { ($0.session.id, $0.session) }, uniquingKeysWith: { _, latest in latest })
        #expect(persistedById["removed-worker"] == nil)
        #expect(persistedById["cleared-worker"] != nil)
        #expect(persistedById["cleared-worker"]?.sourceKind == nil)
        // Pin reconciliation must not recreate a pinned preference for the WS-removed session (m18).
        #expect(store.pinnedSessionsByKey["\(wsJid)#agent:removed-worker"] == nil)
    }

    @Test func malformedOrMissingSessionSnapshotNeverDestructivelyReplacesLocalStore() async throws {
        let wsJid = "web:main"
        let mode = LockedBox("malformed")
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            let path = request.url?.path ?? ""
            if path == "/api/groups" {
                return (200, """
                {"groups":{"web:main":{"name":"Main","folder":"main","is_home":true}},
                 "sessions_by_group":{"web:main":[
                   {"id":"good-row","name":"Good","kind":"conversation","status":"idle","created_at":"2026-12-28T00:01:00Z"},
                   {"broken_row_without_id":true}
                 ]}}
                """)
            }
            if path.hasSuffix("/agents") {
                if mode.value == "missing" {
                    return (200, #"{"total":0,"hasMore":false}"#)
                }
                return (200, #"{"agents":[],"total":0,"hasMore":false}"#)
            }
            return (200, #"{"messages":[],"hasMore":false,"items":[]}"#)
        }
        let store = try makeStore(transport: transport)
        store.apiClient = HappyClawAPIClient(
            baseURL: try #require(URL(string: "https://claw.example")),
            sessionToken: "tok",
            transport: transport
        )
        let identity = try AccountIdentityKey(serverURL: "https://claw.example", userId: "u1")
        let localStore = try LocalStore.openInMemory(account: identity)
        defer { try? localStore.close() }
        let router = store.activeEventRouter
        router.bind(localStore: localStore)
        try await router.commitWorkspacesAndSessions(
            workspaces: [WorkspaceGroup(jid: wsJid, name: "Main", folder: "main", isHome: true)],
            sessions: [
                LocalSessionRow(
                    workspaceJid: wsJid,
                    session: SessionInfo(id: "existing-cached", name: "Cached", kind: "conversation", status: "idle", createdAt: "2026-12-28T00:00:00Z"),
                    updatedAt: Date()
                ),
            ]
        )

        // 1. Bundled response with a dropped malformed element must NOT wipe `existing-cached` from SQLite.
        let executor = AppStoreSyncExecutor(store: store)
        await executor.resync(domains: [.workspaces, .sessions], visibleSessionKeys: [key], resumeID: UUID())
        await router.drainPendingWrites()
        let afterMalformed = Set((try await localStore.reader.fetchSessions()).map(\.session.id))
        #expect(afterMalformed.contains("existing-cached"))
        #expect(afterMalformed.contains("good-row"))

        // 2. Individual `/agents` response missing the collection key OR omitting `hasMore` with `total > count` must NOT wipe SQLite.
        mode.withLock { $0 = "missing" }
        await store.refreshSessions(workspaceJid: wsJid)
        await router.drainPendingWrites()
        let afterMissing = Set((try await localStore.reader.fetchSessions()).map(\.session.id))
        #expect(afterMissing.contains("existing-cached"))
        #expect(!SessionPagingCoordinator.hasConfirmedCompleteSessionList(store: store, in: wsJid))

        // 2b. Contradictory metadata `{"agents":[],"total":25}` (omitting `hasMore`) must infer `hasMore == true` and keep SQLite intact.
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/agents") == true {
                return (200, #"{"agents":[],"total":25}"#)
            }
            return (200, #"{"messages":[],"hasMore":false,"items":[]}"#)
        }
        await store.refreshSessions(workspaceJid: wsJid)
        await router.drainPendingWrites()
        let afterOmittedHasMore = Set((try await localStore.reader.fetchSessions()).map(\.session.id))
        #expect(afterOmittedHasMore.contains("existing-cached"))
        #expect(store.hasMoreSessions(in: wsJid))

        // 2c. A partial head (`hasMore: true`) merged with retained tail rows reaching `total` must NOT mark authoritative completeness or wipe SQLite.
        SessionPagingCoordinator.applySessionWindow(
            store: store,
            workspaceJid: wsJid,
            sessions: [
                SessionInfo(id: "s1", name: "S1", kind: "conversation", status: "idle", createdAt: "2026-12-28T00:02:00Z"),
                SessionInfo(id: "s2", name: "S2", kind: "conversation", status: "idle", createdAt: "2026-12-28T00:01:00Z"),
            ],
            state: SessionPageState(total: 3, hasMore: true)
        )
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/agents") == true {
                return (200, #"{"agents":[{"id":"s1","name":"S1","kind":"conversation","status":"idle","created_at":"2026-12-28T00:02:00Z"}],"total":2,"hasMore":true}"#)
            }
            return (200, #"{"messages":[],"hasMore":false,"items":[]}"#)
        }
        await store.refreshSessions(workspaceJid: wsJid)
        await router.drainPendingWrites()
        #expect(!SessionPagingCoordinator.hasConfirmedCompleteSessionList(store: store, in: wsJid))
        let afterPartialTailMerge = Set((try await localStore.reader.fetchSessions()).map(\.session.id))
        #expect(afterPartialTailMerge.contains("existing-cached"))

        // 2d. Oversized partial `/agents` page (51 rows for limit=50, `hasMore: true`, `total: 100`) must NOT destructively replace SQLite (M22).
        let oversizedRows = (0..<51).map { idx in
            #"{"id":"ov-\#(idx)","name":"OV \#(idx)","kind":"conversation","status":"idle","created_at":"2026-12-28T00:00:00Z"}"#
        }.joined(separator: ",")
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/agents") == true {
                return (200, #"{"agents":[\#(oversizedRows)],"total":100,"hasMore":true}"#)
            }
            return (200, #"{"messages":[],"hasMore":false,"items":[]}"#)
        }
        await store.refreshSessions(workspaceJid: wsJid)
        await router.drainPendingWrites()
        #expect(!SessionPagingCoordinator.hasConfirmedCompleteSessionList(store: store, in: wsJid))
        let afterOversizedPartial = Set((try await localStore.reader.fetchSessions()).map(\.session.id))
        #expect(afterOversizedPartial.contains("existing-cached"))

        // 2e. All-malformed refresh preserves existing in-memory sessions AND keeps live-only rows unconfirmed (M23, #6).
        store.sessionsByWorkspace[wsJid] = [
            SessionInfo(id: "active-conv", name: "Active", kind: "conversation", status: "idle", createdAt: "2026-12-28T00:10:00Z"),
        ]
        SocketEventProjector(store: store).applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid, agentId: "main", status: "running", name: "LiveOnlyMain"
        )))
        #expect(store.sessionPaging.liveOnlySessionIds[wsJid]?.contains("main") == true)
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/agents") == true {
                return (200, #"{"agents":[{"bad":true}],"total":1,"hasMore":false}"#)
            }
            return (200, #"{"messages":[],"hasMore":false,"items":[]}"#)
        }
        await store.refreshSessions(workspaceJid: wsJid)
        #expect(store.sessionsByWorkspace[wsJid]?.contains(where: { $0.id == "active-conv" }) == true)
        #expect(store.sessionPaging.liveOnlySessionIds[wsJid]?.contains("main") == true)
        #expect(!SessionPagingCoordinator.hasConfirmedCompleteSessionList(store: store, in: wsJid))

        // 2f. Duplicate session IDs with `total: 2, hasMore: false` must NOT authorize destructive SQLite replacement (#7).
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/agents") == true {
                return (200, """
                {"agents":[
                  {"id":"dup-a","name":"A1","kind":"conversation","status":"idle","created_at":"2026-12-28T00:01:00Z"},
                  {"id":"dup-a","name":"A2","kind":"conversation","status":"idle","created_at":"2026-12-28T00:02:00Z"}
                ],"total":2,"hasMore":false}
                """)
            }
            return (200, #"{"messages":[],"hasMore":false,"items":[]}"#)
        }
        await store.refreshSessions(workspaceJid: wsJid)
        await router.drainPendingWrites()
        #expect(!SessionPagingCoordinator.hasConfirmedCompleteSessionList(store: store, in: wsJid))
        #expect(Set((try await localStore.reader.fetchSessions()).map(\.session.id)).contains("existing-cached"))

        // 2g. Underreported total (`total: 1` for 2 distinct rows, `hasMore: false`) must NOT authorize replacement (#7).
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/agents") == true {
                return (200, """
                {"agents":[
                  {"id":"u-1","name":"U1","kind":"conversation","status":"idle","created_at":"2026-12-28T00:01:00Z"},
                  {"id":"u-2","name":"U2","kind":"conversation","status":"idle","created_at":"2026-12-28T00:02:00Z"}
                ],"total":1,"hasMore":false}
                """)
            }
            return (200, #"{"messages":[],"hasMore":false,"items":[]}"#)
        }
        await store.refreshSessions(workspaceJid: wsJid)
        await router.drainPendingWrites()
        #expect(!SessionPagingCoordinator.hasConfirmedCompleteSessionList(store: store, in: wsJid))
        #expect(Set((try await localStore.reader.fetchSessions()).map(\.session.id)).contains("existing-cached"))

        // 2h. WS removal clears conversation messages, follow-ups, active runs, and turn traces before recreation (#4).
        let doomedKey = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: "active-conv")
        store.messagesBySessionKey[doomedKey] = [
            ChatMessage(id: "old-msg", chatJid: doomedKey, sender: "u1", senderName: "Me", content: "secret", timestamp: "2026-12-28T00:10:00Z", isFromMe: false)
        ]
        store.followUpsBySessionKey[doomedKey] = [
            QueuedFollowUp(id: "fq-1", chatJid: doomedKey, sender: "u1", senderName: "Me", content: "q", timestamp: "2026-12-28T00:10:00Z", deliveryStatus: "queued", deliveryMode: "queue")
        ]
        store.activeRunIdBySessionKey[doomedKey] = "run-old"
        let traceKey = store.turnTraceCacheKey(chatJid: doomedKey, turnId: "t1")
        store.turnTracesByKey[traceKey] = TurnTraceData(turnId: "t1", thinking: "old", thinkingDurationMs: nil, steps: [])
        SocketEventProjector(store: store).applyCommittedSocketEvent(.agentStatus(AgentStatusEvent(
            workspaceJid: wsJid, agentId: "active-conv", status: "idle", resultSummary: "__removed__"
        )))
        #expect(store.messagesBySessionKey[doomedKey] == nil)
        #expect(store.followUpsBySessionKey[doomedKey] == nil)
        #expect(store.activeRunIdBySessionKey[doomedKey] == nil)
        #expect(store.turnTracesByKey[traceKey] == nil)

        // 3. Legitimate empty authoritative `/agents` response (`agents: []`, `total: 0`, `hasMore: false`) DOES prune obsolete rows.
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/agents") == true {
                return (200, #"{"agents":[],"total":0,"hasMore":false}"#)
            }
            return (200, #"{"messages":[],"hasMore":false,"items":[]}"#)
        }
        await store.refreshSessions(workspaceJid: wsJid)
        await router.drainPendingWrites()
        let afterAuthoritativeEmpty = try await localStore.reader.fetchSessions()
        #expect(afterAuthoritativeEmpty.isEmpty)
        #expect(SessionPagingCoordinator.hasConfirmedCompleteSessionList(store: store, in: wsJid))
    }

    @Test func showMoreSessionsFetchesImmediatelyWhenWorkersDominateLoadedWindow() async throws {
        let wsJid = "web:main"
        let fetched = AsyncStream.makeStream(of: Void.self)
        defer { fetched.continuation.finish() }
        let requestCount = LockedBox(0)
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in
            requestCount.withLock { $0 += 1 }
            fetched.continuation.yield(())
            return (200, #"{"agents":[{"id":"conv-new","name":"New Conv","kind":"conversation","status":"idle","created_at":"2026-12-28T01:00:00Z"}],"total":51,"hasMore":false}"#)
        }
        let store = try makeStore(transport: transport)
        store.apiClient = HappyClawAPIClient(
            baseURL: try #require(URL(string: "https://claw.example")),
            sessionToken: "tok",
            transport: transport
        )
        // 45 folded workers + 5 ordinary conversations (limit=6 already exposes all 5 ordinary conversations).
        let workers = (0..<45).map { idx in
            SessionInfo(id: "w-\(idx)", name: "W\(idx)", kind: "conversation", status: "idle", createdAt: "2026-12-28T00:00:00Z", sourceKind: "work_item")
        }
        let convs = (0..<5).map { idx in
            SessionInfo(id: "c-\(idx)", name: "C\(idx)", kind: "conversation", status: "idle", createdAt: "2026-12-28T00:10:00Z")
        }
        SessionPagingCoordinator.applySessionWindow(
            store: store,
            workspaceJid: wsJid,
            sessions: convs + workers,
            state: SessionPageState(total: 51, hasMore: true)
        )
        store.showMoreSessions(in: wsJid)
        var it = fetched.stream.makeAsyncIterator()
        try #require(await it.next() != nil)
        #expect(requestCount.value == 1)
    }
}
