import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import Testing

/// Fake `GET /api/groups/:jid/agents?limit&offset` server, plus the bundled
/// `GET /api/groups?include_sessions=1&sessions_limit=N` list for the workspace `web:home`.
private final class SessionPagingTransport: HTTPTransport, @unchecked Sendable {
    enum BundleMode: Sendable {
        /// Honours `sessions_limit` and reports `sessions_page_by_group`.
        case paged
        /// Older server: bundles every session and reports no paging metadata.
        case complete
    }

    struct Server: Sendable {
        var sessions: [SessionInfo]
        var bundleMode: BundleMode = .paged
        /// Old servers ignore `limit`/`offset` and return every row without paging fields.
        var ignoresLimit = false
        var failPagesFromOffset: Int?
        /// Holds the next first-page (offset 0) or later-page response until the test calls
        /// `release()`, to interleave a refresh with a load-more deterministically. Each hold applies once.
        var holdNextFirstPage = false
        var holdNextLaterPage = false
    }

    let lock = NSLock()
    var server = Server(sessions: [])
    var requests: [(limit: Int?, offset: Int?)] = []
    /// `cursor` and `view` of each agents request.
    /// `sessions_limit` of each `GET /api/groups` request (`nil` when absent).
    var groupsRequests: [Int?] = []
    private var pendingPermits = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func reset(server: Server) {
        let oldWaiters: [CheckedContinuation<Void, Never>] = lock.withLock {
            self.server = server
            self.requests = []
            self.groupsRequests = []
            self.pendingPermits = 0
            let w = self.waiters
            self.waiters = []
            return w
        }
        oldWaiters.forEach { $0.resume() }
    }

    func release() {
        let next: CheckedContinuation<Void, Never>? = lock.withLock {
            if !waiters.isEmpty {
                return waiters.removeFirst()
            }
            pendingPermits += 1
            return nil
        }
        next?.resume()
    }

    private func waitForRelease() async {
        await withCheckedContinuation { cont in
            let resumeNow: Bool = lock.withLock {
                if pendingPermits > 0 {
                    pendingPermits -= 1
                    return true
                }
                waiters.append(cont)
                return false
            }
            if resumeNow { cont.resume() }
        }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        if let url = request.url, url.path == "/api/groups" {
            return respondWithGroups(url: url)
        }
        guard let url = request.url, url.path.hasSuffix("/agents") else {
            throw URLError(.unsupportedURL)
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let limit = items.first { $0.name == "limit" }?.value.flatMap(Int.init)
        let offset = items.first { $0.name == "offset" }?.value.flatMap(Int.init)
        let (server, hold) = lock.withLock { () -> (Server, Bool) in
            requests.append((limit, offset))
            let snapshot = self.server
            let hold: Bool
            if (offset ?? 0) == 0 {
                hold = snapshot.holdNextFirstPage
                self.server.holdNextFirstPage = false
            } else {
                hold = snapshot.holdNextLaterPage
                self.server.holdNextLaterPage = false
            }
            return (snapshot, hold)
        }
        if let failFrom = server.failPagesFromOffset, (offset ?? 0) >= failFrom {
            return respond(url: url, status: 500, body: Data(#"{"error":"boom"}"#.utf8))
        }
        let encoder = JSONEncoder()
        let body: Data?
        if server.ignoresLimit {
            body = try? encoder.encode(["agents": server.sessions])
        } else {
            let start = min(offset ?? 0, server.sessions.count)
            let end = min(start + min(max(limit ?? 200, 1), 200), server.sessions.count)
            struct Envelope: Encodable {
                let agents: [SessionInfo]
                let total: Int
                let offset: Int
                let limit: Int
                let hasMore: Bool
            }
            body = try? encoder.encode(Envelope(
                agents: Array(server.sessions[start..<end]),
                total: server.sessions.count,
                offset: start,
                limit: limit ?? 200,
                hasMore: end < server.sessions.count
            ))
        }
        if hold {
            await waitForRelease()
        }
        return respond(url: url, status: 200, body: body ?? Data())
    }

    private func respondWithGroups(url: URL) -> (Data, HTTPURLResponse) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let sessionsLimit = items.first { $0.name == "sessions_limit" }?.value.flatMap(Int.init)
        let server = lock.withLock {
            groupsRequests.append(sessionsLimit)
            return self.server
        }
        struct Group: Encodable {
            let name: String
            let folder: String
            let is_my_home: Bool
        }
        struct Page: Encodable {
            let total: Int
            let offset: Int
            let limit: Int
            let hasMore: Bool
        }
        struct Envelope: Encodable {
            let groups: [String: Group]
            let sessions_by_group: [String: [SessionInfo]]
            let sessions_page_by_group: [String: Page]?
        }
        let jid = "web:home"
        let all = server.sessions
        let envelope: Envelope
        if server.bundleMode == .paged, let sessionsLimit {
            let limit = min(max(sessionsLimit, 1), 200)
            let head = Array(all.prefix(limit))
            envelope = Envelope(
                groups: [jid: Group(name: "Home", folder: "home", is_my_home: true)],
                sessions_by_group: [jid: head],
                sessions_page_by_group: [jid: Page(total: all.count, offset: 0, limit: limit, hasMore: head.count < all.count)]
            )
        } else {
            envelope = Envelope(
                groups: [jid: Group(name: "Home", folder: "home", is_my_home: true)],
                sessions_by_group: [jid: all],
                sessions_page_by_group: nil
            )
        }
        return respond(url: url, status: 200, body: (try? JSONEncoder().encode(envelope)) ?? Data())
    }

    private func respond(url: URL, status: Int, body: Data) -> (Data, HTTPURLResponse) {
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        return (body, response)
    }
}

private final class PagingCredentialStore: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@Suite("Session list server paging", .timeLimit(.minutes(1)))
@MainActor
struct SessionPagingTests {
    private static let workspace = "web:home"
    private let transport = SessionPagingTransport()

    /// Newest first; `pinned` rows carry a pin. Mirrors the server's pinned-first order.
    private static func serverSessions(count: Int, pinned: Int = 0) -> [SessionInfo] {
        (0..<count).map { index in
            let minute = String(format: "%02d", (count - index) % 60)
            let hour = String(format: "%02d", (count - index) / 60 % 24)
            return SessionInfo(
                id: "s\(index)",
                name: "Session \(index)",
                createdAt: "2026-01-01T00:00:00Z",
                lastActiveAt: "2026-06-0\(1 + (count - index) / 1440)T\(hour):\(minute):00Z",
                pinnedAt: index < pinned ? "2026-06-20T00:00:0\(index)Z" : nil
            )
        }
    }

    private func makeStore(server: SessionPagingTransport.Server) throws -> (AppStore, () -> Void) {
        transport.reset(server: server)
        let suite = "io.happyclaw.tests.paging.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let store = AppStore(
            keychain: PagingCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
            autoRestore: false, enableWebSocket: false
        )
        store.apiClient = store.makeAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig"
        )
        return (store, { defaults.removePersistentDomain(forName: suite) })
    }

    /// Creates an `AppEnvironment` + `AccountSession` with two distinct `SceneSession` instances.
    private func makeEnvironmentWithTwoScenes(
        server: SessionPagingTransport.Server
    ) throws -> (env: AppEnvironment, session: AccountSession, sceneA: SceneSession, sceneB: SceneSession, cleanup: () -> Void) {
        transport.reset(server: server)
        let suite = "io.happyclaw.tests.paging.scenes.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let env = AppEnvironment(
            keychain: PagingCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://claw.example.com",
            username: "alice"
        )
        session.store.apiClient = session.store.makeAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig"
        )
        let sceneA = env.makeSceneSession(isMainWindow: true)
        let sceneB = env.makeSceneSession(isMainWindow: true)
        return (env, session, sceneA, sceneB, { defaults.removePersistentDomain(forName: suite) })
    }

    private func laterPageOffsets() -> [Int?] {
        requests().filter { ($0.offset ?? 0) > 0 }.map(\.offset)
    }

    private func requests() -> [(limit: Int?, offset: Int?)] {
        transport.lock.withLock { transport.requests }
    }

    /// Waits (bounded) until the fake server has received `count` requests, so a started task is known
    /// to have its request in flight before the test starts the competing one.
    private func waitForRequests(_ count: Int) async throws {
        for _ in 0..<400 where requests().count < count {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(requests().count >= count)
    }

    @Test("First load fetches one page, load more appends by offset without duplicates")
    func firstPageThenLoadMore() async throws {
        let (store, cleanup) = try makeStore(server: .init(sessions: Self.serverSessions(count: 120, pinned: 2)))
        defer { cleanup() }

        await store.refreshSessions(workspaceJid: Self.workspace)
        #expect(store.sessionsByWorkspace[Self.workspace]?.count == 50)
        #expect(store.hasMoreSessions(in: Self.workspace))
        #expect(store.sessionTotal(in: Self.workspace) == 120)
        #expect(store.unloadedSessionCount(in: Self.workspace) == 70)
        #expect(requests().map(\.limit) == [50])

        await store.loadMoreSessions(workspaceJid: Self.workspace)
        let afterSecond = try #require(store.sessionsByWorkspace[Self.workspace])
        #expect(afterSecond.count == 98)
        #expect(Set(afterSecond.map(\.id)).count == afterSecond.count)
        #expect(requests().last?.offset == 48)

        await store.loadMoreSessions(workspaceJid: Self.workspace)
        let all = try #require(store.sessionsByWorkspace[Self.workspace])
        #expect(all.count == 120)
        #expect(Set(all.map(\.id)).count == 120)
        #expect(!store.hasMoreSessions(in: Self.workspace))
        #expect(store.unloadedSessionCount(in: Self.workspace) == 0)
        // Pinned sessions stay first after merging.
        let pinnedHead = all.prefix(2).allSatisfy { $0.isPinned }
        let pinnedTail = all.dropFirst(2).contains { $0.isPinned }
        #expect(pinnedHead)
        #expect(!pinnedTail)
    }

    @Test("Pull-to-refresh keeps every loaded page and picks up server changes")
    func refreshKeepsLoadedPages() async throws {
        let (store, cleanup) = try makeStore(server: .init(sessions: Self.serverSessions(count: 130)))
        defer { cleanup() }
        await store.refreshSessions(workspaceJid: Self.workspace)
        await store.loadMoreSessions(workspaceJid: Self.workspace)
        #expect(store.sessionsByWorkspace[Self.workspace]?.count == 98)

        // A new session arrives at the top on the server.
        transport.lock.withLock {
            let fresh = SessionInfo(id: "new", name: "New", createdAt: "2026-07-01T00:00:00Z", lastActiveAt: "2026-07-01T00:00:00Z")
            transport.server.sessions.insert(fresh, at: 0)
        }
        await store.refreshSessions(workspaceJid: Self.workspace)
        let list = try #require(store.sessionsByWorkspace[Self.workspace])
        #expect(list.count >= 98)
        #expect(list.first?.id == "new")
        #expect(Set(list.map(\.id)).count == list.count)
        #expect(store.sessionTotal(in: Self.workspace) == 131)
        #expect(store.hasMoreSessions(in: Self.workspace))
        // One request covering the rows the user paged to.
        #expect(requests().last?.limit == 98)
        #expect(requests().last?.offset == 0)
    }

    @Test("After search loads every page, a refresh is one first-page request and keeps the loaded rows")
    func refreshAfterSearchIsOneRequest() async throws {
        let (store, cleanup) = try makeStore(server: .init(sessions: Self.serverSessions(count: 300)))
        defer { cleanup() }
        await store.refreshSessions(workspaceJid: Self.workspace)
        await store.loadAllSessionPages(workspaceJids: [Self.workspace])
        #expect(store.sessionsByWorkspace[Self.workspace]?.count == 300)
        // Search pages by the largest page size: 50, then 248 and 300 rows.
        let searchLimits = requests().dropFirst().map(\.limit)
        #expect(searchLimits == [200, 200])

        let before = requests().count
        await store.refreshSessions(workspaceJid: Self.workspace)
        let refreshRequests = requests().dropFirst(before)
        #expect(refreshRequests.count == 1)
        #expect(refreshRequests.first?.limit == 50)
        #expect(refreshRequests.first?.offset == 0)
        let list = try #require(store.sessionsByWorkspace[Self.workspace])
        #expect(list.count == 300)
        #expect(Set(list.map(\.id)).count == 300)
    }

    @Test("Refresh drops sessions deleted inside its window and keeps the loaded tail")
    func refreshDropsDeletedRows() async throws {
        let (store, cleanup) = try makeStore(server: .init(sessions: Self.serverSessions(count: 200)))
        defer { cleanup() }
        await store.refreshSessions(workspaceJid: Self.workspace)
        await store.loadAllSessionPages(workspaceJids: [Self.workspace])
        transport.lock.withLock {
            transport.server.sessions.removeAll { $0.id == "s10" }
        }
        await store.refreshSessions(workspaceJid: Self.workspace)
        let ids = try #require(store.sessionsByWorkspace[Self.workspace]).map(\.id)
        #expect(!ids.contains("s10"))
        #expect(ids.count == 199)
        #expect(ids.last == "s199")
    }

    @Test("A list restored from the cache is replaced by the refreshed head, not kept past it")
    func cachedListIsReplacedOnRefresh() async throws {
        let (store, cleanup) = try makeStore(server: .init(sessions: Self.serverSessions(count: 120)))
        defer { cleanup() }
        var cached = Self.serverSessions(count: 120)
        cached.append(SessionInfo(id: "gone", name: "Gone", createdAt: "2025-01-01T00:00:00Z"))
        store.sessionsByWorkspace[Self.workspace] = cached
        await store.refreshSessions(workspaceJid: Self.workspace)
        let ids = try #require(store.sessionsByWorkspace[Self.workspace]).map(\.id)
        #expect(ids.count == 50)
        #expect(!ids.contains("gone"))
    }

    @Test("A refresh finishing after a load-more keeps the page that load-more added")
    func slowRefreshKeepsConcurrentLoadMore() async throws {
        let (store, cleanup) = try makeStore(server: .init(sessions: Self.serverSessions(count: 200)))
        defer { cleanup() }
        await store.refreshSessions(workspaceJid: Self.workspace)
        transport.lock.withLock { transport.server.holdNextFirstPage = true }

        let refresh = Task { await store.refreshSessions(workspaceJid: Self.workspace) }
        try await waitForRequests(2)
        await store.loadMoreSessions(workspaceJid: Self.workspace)
        #expect(store.sessionsByWorkspace[Self.workspace]?.count == 98)
        transport.release()
        await refresh.value

        let ids = try #require(store.sessionsByWorkspace[Self.workspace]).map(\.id)
        #expect(ids.count == 98)
        #expect(Set(ids).count == 98)
        #expect(ids == (0..<98).map { "s\($0)" })
    }

    @Test("A load-more that returns after a refresh is fetched again against the refreshed list, without gaps")
    func staleLoadMoreIsRetried() async throws {
        let (store, cleanup) = try makeStore(server: .init(sessions: Self.serverSessions(count: 200)))
        defer { cleanup() }
        await store.refreshSessions(workspaceJid: Self.workspace)
        transport.lock.withLock {
            transport.server.holdNextLaterPage = true
            let fresh = (0..<5).map { index in
                SessionInfo(id: "new\(index)", name: "New", createdAt: "2026-07-01T00:00:00Z", lastActiveAt: "2026-07-0\(index + 1)T00:00:00Z")
            }
            transport.server.sessions.insert(contentsOf: fresh.reversed(), at: 0)
        }

        let loadMore = Task { await store.loadMoreSessions(workspaceJid: Self.workspace) }
        try await waitForRequests(2)
        await store.refreshSessions(workspaceJid: Self.workspace)
        transport.release()
        await loadMore.value

        let server = transport.lock.withLock { transport.server.sessions }
        let ids = try #require(store.sessionsByWorkspace[Self.workspace]).map(\.id)
        #expect(Set(ids).count == ids.count)
        // Contiguous with the server order: no rows skipped between the refreshed head and the next page.
        #expect(ids == server.prefix(ids.count).map(\.id))
        #expect(ids.count == 103)
        // The first load-more page was dropped and requested again from the refreshed offset.
        #expect(laterPageOffsets() == [48, 53])
    }

    @Test("A refresh triggered from one SceneSession keeps loaded pages and independent selections across both scenes")
    func secondSceneRefreshKeepsLoadedPages() async throws {
        let (_, session, sceneA, sceneB, cleanup) = try makeEnvironmentWithTwoScenes(
            server: .init(sessions: Self.serverSessions(count: 200))
        )
        defer { cleanup() }
        #expect(sceneA !== sceneB)
        #expect(sceneA.store === session.store && sceneB.store === session.store)

        await sceneA.store.refreshSessions(workspaceJid: Self.workspace)
        await sceneA.store.loadAllSessionPages(workspaceJids: [Self.workspace])
        #expect(session.store.sessionsByWorkspace[Self.workspace]?.count == 200)

        await sceneA.selectSession(workspaceJid: Self.workspace, sessionId: "s0", loadContent: false)
        await sceneB.selectSession(workspaceJid: Self.workspace, sessionId: "s150", loadContent: false)

        let before = requests().count
        await sceneB.store.refreshSessions(workspaceJid: Self.workspace)
        let refreshRequests = requests().dropFirst(before)
        #expect(refreshRequests.count == 1)
        #expect(refreshRequests.first?.limit == 50)
        let ids = try #require(session.store.sessionsByWorkspace[Self.workspace]).map(\.id)
        #expect(ids == (0..<200).map { "s\($0)" })
        #expect(sceneA.selectedSessionId == "s0")
        #expect(sceneB.selectedSessionId == "s150")
    }

    @Test("Concurrent load-more and refresh across two SceneSessions share one in-flight page and stay contiguous")
    func concurrentSceneRefreshAndLoadMoreStayContiguous() async throws {
        let (_, session, sceneA, sceneB, cleanup) = try makeEnvironmentWithTwoScenes(
            server: .init(sessions: Self.serverSessions(count: 200))
        )
        defer { cleanup() }
        #expect(sceneA !== sceneB)

        await sceneA.store.refreshSessions(workspaceJid: Self.workspace)
        await sceneA.selectSession(workspaceJid: Self.workspace, sessionId: "s0", loadContent: false)
        await sceneB.selectSession(workspaceJid: Self.workspace, sessionId: "s1", loadContent: false)
        transport.lock.withLock {
            transport.server.holdNextLaterPage = true
            let fresh = (0..<5).map { index in
                SessionInfo(id: "new\(index)", name: "New", createdAt: "2026-07-01T00:00:00Z", lastActiveAt: "2026-07-0\(index + 1)T00:00:00Z")
            }
            transport.server.sessions.insert(contentsOf: fresh.reversed(), at: 0)
        }

        let loadMore = Task { await sceneA.store.loadMoreSessions(workspaceJid: Self.workspace) }
        try await waitForRequests(2)
        // Second scene scrolls to the end too: joins the shared in-flight page instead of resending it.
        let otherLoadMore = Task { await sceneB.store.loadMoreSessions(workspaceJid: Self.workspace) }
        await sceneB.store.refreshSessions(workspaceJid: Self.workspace)
        transport.release()
        await loadMore.value
        await otherLoadMore.value

        let server = transport.lock.withLock { transport.server.sessions }
        let ids = try #require(session.store.sessionsByWorkspace[Self.workspace]).map(\.id)
        #expect(ids == server.prefix(ids.count).map(\.id))
        #expect(ids.count == 103)
        #expect(laterPageOffsets() == [48, 53])
        #expect(sceneA.selectedSessionId == "s0")
        #expect(sceneB.selectedSessionId == "s1")
    }

    @Test("A deep link waits for an in-flight page instead of reporting the session missing")
    func ensureSessionLoadedWaitsForInFlightPage() async throws {
        let (store, cleanup) = try makeStore(server: .init(sessions: Self.serverSessions(count: 150)))
        defer { cleanup() }
        await store.refreshSessions(workspaceJid: Self.workspace)
        transport.lock.withLock { transport.server.holdNextLaterPage = true }

        let loadMore = Task { await store.loadMoreSessions(workspaceJid: Self.workspace) }
        try await waitForRequests(2)
        let ensure = Task { await store.ensureSessionLoaded(workspaceJid: Self.workspace, sessionId: "s70") }
        // Release the page only once the deep link is waiting on it.
        for _ in 0..<400 where store.sharedData.sessionPageLoads[Self.workspace]?.waiters != 1 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(store.sharedData.sessionPageLoads[Self.workspace]?.waiters == 1)
        transport.release()
        await loadMore.value
        let found = await ensure.value
        #expect(found)
        #expect(laterPageOffsets() == [48])
    }

    @Test("An old server that ignores limit falls back to the full list")
    func oldServerFallsBackToFullList() async throws {
        let (store, cleanup) = try makeStore(server: .init(sessions: Self.serverSessions(count: 80), ignoresLimit: true))
        defer { cleanup() }
        await store.refreshSessions(workspaceJid: Self.workspace)
        #expect(store.sessionsByWorkspace[Self.workspace]?.count == 80)
        #expect(!store.hasMoreSessions(in: Self.workspace))
        #expect(store.unloadedSessionCount(in: Self.workspace) == 0)
        await store.loadMoreSessions(workspaceJid: Self.workspace)
        #expect(requests().count == 1)
    }

    @Test("A session beyond the loaded pages is fetched on demand")
    func ensureSessionLoaded() async throws {
        let (store, cleanup) = try makeStore(server: .init(sessions: Self.serverSessions(count: 150)))
        defer { cleanup() }
        await store.refreshSessions(workspaceJid: Self.workspace)
        #expect(store.sessionsByWorkspace[Self.workspace]?.contains { $0.id == "s140" } == false)
        #expect(await store.ensureSessionLoaded(workspaceJid: Self.workspace, sessionId: "s140"))
        #expect(store.sessionsByWorkspace[Self.workspace]?.contains { $0.id == "s140" } == true)
        #expect(await store.ensureSessionLoaded(workspaceJid: Self.workspace, sessionId: "missing") == false)
    }

    @Test("A deep link to a session far down the list pages by the largest page size")
    func ensureDeepSessionUsesLargePages() async throws {
        let (store, cleanup) = try makeStore(server: .init(sessions: Self.serverSessions(count: 2_000)))
        defer { cleanup() }
        await store.refreshSessions(workspaceJid: Self.workspace)
        #expect(await store.ensureSessionLoaded(workspaceJid: Self.workspace, sessionId: "s1500"))
        let later = requests().filter { ($0.offset ?? 0) > 0 }
        let limits = Set(later.map(\.limit))
        // 50 rows, then 198 new rows per request (2-row overlap): 8 requests reach row 1501.
        #expect(later.count == 8)
        #expect(limits == [200])
        // Deep links do not grow later refreshes.
        let before = requests().count
        await store.refreshSessions(workspaceJid: Self.workspace)
        let refreshLimits = requests().dropFirst(before).map(\.limit)
        #expect(refreshLimits == [50])
    }

    @Test("The bundled workspace list carries the first page; load more continues from it by offset")
    func bundledFirstPageThenLoadMore() async throws {
        let all = Self.serverSessions(count: 120, pinned: 2)
        let (store, cleanup) = try makeStore(server: .init(sessions: all))
        defer { cleanup() }

        await store.refreshWorkspaces()
        #expect(transport.lock.withLock { transport.groupsRequests } == [SessionListPaging.pageSize])
        let head = try #require(store.sessionsByWorkspace[Self.workspace])
        #expect(head.map(\.id) == all.prefix(50).map(\.id))
        #expect(head.filter(\.isPinned).count == 2)
        #expect(store.hasMoreSessions(in: Self.workspace))
        #expect(store.sessionTotal(in: Self.workspace) == 120)
        #expect(requests().isEmpty)

        await store.loadMoreSessions(workspaceJid: Self.workspace)
        #expect(requests().map(\.offset) == [48])
        #expect(store.sessionsByWorkspace[Self.workspace]?.count == 98)

        // A later bundled refresh brings the head again and keeps the pages loaded past it.
        await store.refreshWorkspaces()
        let afterRefresh = try #require(store.sessionsByWorkspace[Self.workspace])
        #expect(afterRefresh.count == 98)
        #expect(Set(afterRefresh.map(\.id)).count == 98)
        #expect(store.hasMoreSessions(in: Self.workspace))

        await store.loadMoreSessions(workspaceJid: Self.workspace)
        let complete = try #require(store.sessionsByWorkspace[Self.workspace])
        #expect(complete.map(\.id) == all.map(\.id))
        #expect(!store.hasMoreSessions(in: Self.workspace))
    }

    @Test("A bundle that fits in one page, or an older server without paging metadata, is complete")
    func bundledCompleteLists() async throws {
        let small = Self.serverSessions(count: 30)
        let (store, cleanup) = try makeStore(server: .init(sessions: small))
        defer { cleanup() }
        await store.refreshWorkspaces()
        #expect(store.sessionsByWorkspace[Self.workspace]?.count == 30)
        #expect(!store.hasMoreSessions(in: Self.workspace))

        let many = Self.serverSessions(count: 120, pinned: 1)
        let (old, cleanupOld) = try makeStore(server: .init(sessions: many, bundleMode: .complete))
        defer { cleanupOld() }
        await old.refreshWorkspaces()
        #expect(old.sessionsByWorkspace[Self.workspace]?.map(\.id) == many.map(\.id))
        #expect(!old.hasMoreSessions(in: Self.workspace))
        await old.loadMoreSessions(workspaceJid: Self.workspace)
        #expect(requests().isEmpty)
    }

    @Test("A bundled first page does not unpin sessions it does not carry; their own page reconciles them")
    func bundledPageKeepsPinsOutsideTheHead() async throws {
        let all = Self.serverSessions(count: 120, pinned: 2)
        let (store, cleanup) = try makeStore(server: .init(sessions: all))
        defer { cleanup() }
        // A pin recorded earlier (another device, iCloud) for a session past the first page.
        let farKey = "\(Self.workspace)#agent:s100"
        let recorded = SyncedSessionPin(pinned: true, pinnedAt: "2026-06-19T00:00:00Z", updatedAt: 1)
        store.pinnedSessionsByKey[farKey] = recorded

        await store.refreshWorkspaces()
        #expect(store.sessionsByWorkspace[Self.workspace]?.contains { $0.id == "s100" } == false)
        #expect(store.pinnedSessionsByKey[farKey] == recorded)
        #expect(store.pinnedSessionsByKey["\(Self.workspace)#agent:s0"]?.pinned == true)
        #expect(store.pinnedSessionsByKey["\(Self.workspace)#agent:s1"]?.pinned == true)

        // Once its page loads, the server's state for it wins (it is not pinned there).
        await store.loadMoreSessions(workspaceJid: Self.workspace)
        await store.loadMoreSessions(workspaceJid: Self.workspace)
        #expect(store.sessionsByWorkspace[Self.workspace]?.contains { $0.id == "s100" } == true)
        #expect(store.pinnedSessionsByKey[farKey]?.pinned == false)
    }

    @Test("A failed next page after a bundled first page keeps the head and its paging state")
    func bundledPageThenLoadMoreFails() async throws {
        let (store, cleanup) = try makeStore(
            server: .init(sessions: Self.serverSessions(count: 120), failPagesFromOffset: 1)
        )
        defer { cleanup() }
        await store.refreshWorkspaces()
        #expect(store.sessionsByWorkspace[Self.workspace]?.count == 50)
        store.chatError = nil

        let outcome = await store.loadMoreSessions(workspaceJid: Self.workspace)
        guard case .failed(let message) = outcome else {
            Issue.record("expected a failed page, got \(outcome)")
            return
        }
        #expect(message.contains("加载更多会话失败"))
        #expect(store.sessionsByWorkspace[Self.workspace]?.count == 50)
        #expect(store.hasMoreSessions(in: Self.workspace))
        #expect(store.sessionTotal(in: Self.workspace) == 120)
        // Callers without their own failure UI get the banner; the feed model opts out (below).
        #expect(store.chatError == message)

        store.chatError = nil
        let quiet = await store.loadMoreSessions(workspaceJid: Self.workspace, reportsFailure: false)
        guard case .failed = quiet else {
            Issue.record("expected a failed page, got \(quiet)")
            return
        }
        #expect(store.chatError == nil)
    }

    @Test("A deep link whose page fails reports it instead of failing silently")
    func ensureSessionLoadedReportsFailure() async throws {
        let (store, cleanup) = try makeStore(
            server: .init(sessions: Self.serverSessions(count: 150), failPagesFromOffset: 1)
        )
        defer { cleanup() }
        await store.refreshSessions(workspaceJid: Self.workspace)
        let found = await store.ensureSessionLoaded(workspaceJid: Self.workspace, sessionId: "s140")
        #expect(!found)
        #expect(store.chatError?.contains("加载更多会话失败") == true)
    }

    @Test("A complete list applied while a load-more is in flight drops that page and stays complete")
    func completeListInvalidatesLoadMore() async throws {
        let all = Self.serverSessions(count: 150)
        let (store, cleanup) = try makeStore(server: .init(sessions: all))
        defer { cleanup() }
        await store.refreshSessions(workspaceJid: Self.workspace)
        transport.lock.withLock { transport.server.holdNextLaterPage = true }

        let loadMore = Task { await store.loadMoreSessions(workspaceJid: Self.workspace) }
        try await waitForRequests(2)
        // What the bundled workspaces-with-sessions response does: a complete list, no paging state.
        store.applyRefreshedSessionHead(workspaceJid: Self.workspace, head: all, state: nil)
        transport.release()
        await loadMore.value

        let ids = try #require(store.sessionsByWorkspace[Self.workspace]).map(\.id)
        #expect(ids == all.map(\.id))
        #expect(!store.hasMoreSessions(in: Self.workspace))
        #expect(laterPageOffsets() == [48])
    }

    @Test("Search loads every remaining page; a failing page stops it, keeps rows and shows the error")
    func loadAllAndFailure() async throws {
        let (store, cleanup) = try makeStore(server: .init(sessions: Self.serverSessions(count: 160)))
        defer { cleanup() }
        store.workspaces = []
        await store.refreshSessions(workspaceJid: Self.workspace)
        await store.loadAllSessionPages(workspaceJids: [Self.workspace])
        #expect(store.sessionsByWorkspace[Self.workspace]?.count == 160)
        #expect(!store.hasMoreSessions(in: Self.workspace))

        let (failing, cleanupFailing) = try makeStore(server: .init(sessions: Self.serverSessions(count: 160), failPagesFromOffset: 1))
        defer { cleanupFailing() }
        await failing.refreshSessions(workspaceJid: Self.workspace)
        await failing.loadAllSessionPages(workspaceJids: [Self.workspace])
        #expect(failing.sessionsByWorkspace[Self.workspace]?.count == 50)
        #expect(failing.hasMoreSessions(in: Self.workspace))
        // Search has no failure UI of its own: the error must reach the banner, not vanish.
        #expect(failing.chatError?.contains("加载更多会话失败") == true)
    }

    @Test("The feed holds back rows that unloaded sessions could precede")
    func feedFrontierCut() async throws {
        let (store, cleanup) = try makeStore(server: .init(sessions: []))
        defer { cleanup() }
        func row(_ id: String, _ day: Int) -> SessionInfo {
            SessionInfo(id: id, name: id, createdAt: "2026-01-01T00:00:00Z", lastActiveAt: "2026-06-\(String(format: "%02d", day))T00:00:00Z")
        }
        store.sessionsByWorkspace = ["a": [row("a1", 20), row("a2", 10)], "b": [row("b1", 15), row("b2", 5)]]
        store.sessionPageStateByWorkspace = ["a": SessionPageState(total: 9, hasMore: true)]
        let feed = ["a1", "b1", "a2", "b2"].compactMap { id in
            store.sessionsByWorkspace.values.flatMap { $0 }.first { $0.id == id }
        }
        let cut = store.feedFrontierCut(feed, session: { $0 }, workspaceJids: ["a", "b"])
        #expect(cut.visible.map(\.id) == ["a1", "b1", "a2"])
        #expect(cut.frontierWorkspaceJid == "a")
        let scoped = store.feedFrontierCut(feed, session: { $0 }, workspaceJids: ["b"])
        #expect(scoped.visible.count == 4)
        #expect(scoped.frontierWorkspaceJid == nil)
    }

    @Test("The active timeline is rebuilt only when its inputs change")
    func activeMessagesMemo() throws {
        let (store, cleanup) = try makeStore(server: .init(sessions: []))
        defer { cleanup() }
        store.selectedWorkspaceJid = Self.workspace
        store.selectedSessionId = "s1"
        let key = try #require(store.activeSessionKey)
        store.messagesBySessionKey[key] = [
            ChatMessage(id: "m1", chatJid: key, sender: "u", senderName: "我", content: "hi", timestamp: "2026-12-06T00:00:00Z", isFromMe: false),
        ]
        let before = store.activeMessagesMemo.rebuildCount
        _ = store.activeMessages
        _ = store.activeMessages
        _ = store.activeMessages
        #expect(store.activeMessagesMemo.rebuildCount == before + 1)
        store.messagesBySessionKey[key]?.append(
            ChatMessage(id: "m2", chatJid: key, sender: "u", senderName: "我", content: "again", timestamp: "2026-12-06T00:01:00Z", isFromMe: false)
        )
        #expect(store.activeMessages.map(\.id) == ["m1", "m2"])
        #expect(store.activeMessagesMemo.rebuildCount == before + 2)
    }

    @Test("Directory rows count unloaded server pages as more, except while searching")
    func directoryRowsIncludeUnloadedSessions() {
        let ws = WorkspaceGroup(jid: "web:paged", name: "分页", folder: "paged", isHome: false, isMyHome: false)
        let sessions = (1...3).map { SessionInfo(id: "s\($0)", name: "会话 \($0)", createdAt: "2026-12-06T00:00:0\($0)Z") }
        func rows(query: String) -> [HCWorkspaceDirectoryRow] {
            HCWorkspaceDirectoryLayout.rows(
                workspaces: [ws],
                sessionsByWorkspace: [ws.jid: sessions],
                trimmedQuery: query,
                isLoadingSessions: false,
                isWorkspaceExpanded: { _ in true },
                visibleSessionLimit: { _ in 6 },
                initialSessionsPerWorkspace: 6,
                unloadedSessionCount: { _ in 40 }
            )
        }
        let browsing = rows(query: "")
        #expect(browsing.last?.id == "ws-more#web:paged")
        if case let .showMore(_, remaining)? = browsing.last?.kind {
            #expect(remaining == 40)
        } else {
            Issue.record("expected a show-more row")
        }
        if case let .workspaceHeader(_, _, total, _, _, _)? = browsing.first?.kind {
            #expect(total == 43)
        } else {
            Issue.record("expected a workspace header")
        }
        let searching = rows(query: "会话")
        #expect(!searching.contains { $0.id == "ws-more#web:paged" })
    }

    /// Waits for the model's background fill to finish (no polling).
    private func settle(_ model: SessionFeedModel) async {
        await model.awaitFill()
        #expect(model.loadState != .loading)
    }

    @Test("Switching the feed's scope folds expanded automation groups again")
    func feedModelScopeFoldsGroups() throws {
        let (store, cleanup) = try makeStore(server: .init(sessions: []))
        defer { cleanup() }
        let model = SessionFeedModel(store: store)
        model.toggleGroup("automation::today")
        #expect(model.expandedGroupIds == ["automation::today"])
        model.setScope(.workspace(Self.workspace))
        #expect(model.expandedGroupIds.isEmpty)
        model.toggleGroup("automation::today")
        model.toggleGroup("automation::today")
        #expect(model.expandedGroupIds.isEmpty)
    }

    @Test("The feed model shows screenfuls, reports a failed page under the list and retries it")
    func feedModelPagingAndRetry() async throws {
        var server = SessionPagingTransport.Server(sessions: Self.serverSessions(count: 120))
        server.failPagesFromOffset = 48
        let (store, cleanup) = try makeStore(server: server)
        defer { cleanup() }
        store.workspaces = [WorkspaceGroup(jid: Self.workspace, name: "Home", folder: "home", isHome: true)]
        await store.refreshSessions(workspaceJid: Self.workspace)

        let model = SessionFeedModel(store: store)
        model.start()
        #expect(model.loadState == .idle)
        #expect(model.rows(of: model.snapshot).count == 25)

        model.needMore()
        #expect(model.rows(of: model.snapshot).count == 50)
        model.needMore()
        await settle(model)
        guard case .failed(let message) = model.loadState else {
            Issue.record("expected a failed page, got \(model.loadState)")
            return
        }
        #expect(message.contains("加载更多会话失败"))
        #expect(store.chatError == nil)
        // A failed list ignores further scrolling until retried.
        model.needMore()
        #expect(model.limit == 75)

        transport.lock.withLock { transport.server.failPagesFromOffset = nil }
        model.retry()
        await settle(model)
        #expect(model.loadState == .idle)
        #expect(model.rows(of: model.snapshot).count == 75)

        for _ in 0..<10 where model.loadState != .exhausted {
            model.needMore()
            await settle(model)
        }
        #expect(model.loadState == .exhausted)
        let ids = model.rows(of: model.snapshot).map(\.session.id)
        #expect(ids.count == 120)
        #expect(Set(ids).count == 120)
        #expect(ids == SessionOrdering.sort(store.sessionsByWorkspace[Self.workspace] ?? []).map(\.id))
    }

    @Test("An active status filter keeps loading pages so its rows and counts cover every session")
    func statusFilterLoadsEveryPage() async throws {
        let (store, cleanup) = try makeStore(server: .init(sessions: Self.serverSessions(count: 120)))
        defer { cleanup() }
        store.workspaces = [WorkspaceGroup(jid: Self.workspace, name: "Home", folder: "home", isHome: true)]
        await store.refreshSessions(workspaceJid: Self.workspace)
        #expect(store.hasMoreSessions(in: Self.workspace))

        let model = SessionFeedModel(store: store)
        model.start()
        model.sync()
        #expect(model.statusCountsArePartial)
        model.statusFilter = .failed
        await settle(model)
        #expect(!store.hasMoreSessions(in: Self.workspace))
        #expect(store.sessionsByWorkspace[Self.workspace]?.count == 120)
        #expect(!model.statusCountsArePartial)
    }

    @Test("loadMoreSessions advances through cursor pages, keeps tail cursor across head refresh, and falls back to offset on 400")
    func loadMoreCursorHappyPathTailRefreshAnd400Fallback() async throws {
        final class CursorTestState: @unchecked Sendable {
            private let lock = NSLock()
            private var queries: [[String: String]] = []
            private var rejectCursor: String?
            func record(_ query: [String: String]) { lock.withLock { queries.append(query) } }
            func setReject(_ cursor: String?) { lock.withLock { rejectCursor = cursor } }
            func shouldReject(_ cursor: String) -> Bool {
                lock.withLock {
                    guard rejectCursor == cursor else { return false }
                    rejectCursor = nil
                    return true
                }
            }
            var snapshot: [[String: String]] { lock.withLock { queries } }
            func resetQueries() { lock.withLock { queries.removeAll() } }
        }
        let suite = "hc-cursor-paging-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let all = Self.serverSessions(count: 130)
        let workspaceJid = Self.workspace
        let state = CursorTestState()

        let stub = StubHTTPTransport { request in
            let url = try #require(request.url)
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let query = Dictionary(items.compactMap { item in item.value.map { (item.name, $0) } }, uniquingKeysWith: { _, latest in latest })
            if url.path == "/api/groups" {
                let head = Array(all.prefix(50))
                struct Page: Encodable { let total: Int; let limit: Int; let hasMore: Bool; let nextCursor: String? }
                struct Group: Encodable { let name: String; let folder: String; let is_home: Bool }
                struct Body: Encodable {
                    let groups: [String: Group]
                    let sessions_by_group: [String: [SessionInfo]]
                    let sessions_page_by_group: [String: Page]
                }
                let data = try JSONEncoder().encode(Body(
                    groups: [workspaceJid: Group(name: "Home", folder: "home", is_home: true)],
                    sessions_by_group: [workspaceJid: head],
                    sessions_page_by_group: [workspaceJid: Page(total: all.count, limit: 50, hasMore: true, nextCursor: "cur-50")]
                ))
                return StubHTTPTransport.response(for: request, status: 200, data: data)
            }
            guard url.path.hasSuffix("/agents") else {
                return StubHTTPTransport.response(for: request, status: 404, body: #"{"error":"not found"}"#)
            }

            state.record(query)
            struct AgentsBody: Encodable { let agents: [SessionInfo]; let total: Int; let hasMore: Bool; let nextCursor: String? }
            if let cursor = query["cursor"] {
                if state.shouldReject(cursor) {
                    return StubHTTPTransport.response(for: request, status: 400, body: #"{"error":"Invalid cursor"}"#)
                }
                if cursor == "cur-50" {
                    let slice = Array(all[50..<100])
                    let data = try JSONEncoder().encode(AgentsBody(agents: slice, total: all.count, hasMore: true, nextCursor: "cur-100"))
                    return StubHTTPTransport.response(for: request, status: 200, data: data)
                }
                if cursor == "cur-100" {
                    let slice = Array(all[100..<130])
                    let data = try JSONEncoder().encode(AgentsBody(agents: slice, total: all.count, hasMore: false, nextCursor: nil))
                    return StubHTTPTransport.response(for: request, status: 200, data: data)
                }
                return StubHTTPTransport.response(for: request, status: 400, body: #"{"error":"Invalid cursor"}"#)
            }

            let offset = query["offset"].flatMap(Int.init) ?? 0
            let slice = Array(all.dropFirst(offset).prefix(50))
            let hasMore = offset + slice.count < all.count
            let data = try JSONEncoder().encode(AgentsBody(agents: slice, total: all.count, hasMore: hasMore, nextCursor: nil))
            return StubHTTPTransport.response(for: request, status: 200, data: data)
        }

        let store = AppStore(
            keychain: PagingCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: stub,
            stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("hc-cursor-\(UUID().uuidString)"),
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: stub)
        store.connectionState = .connected(demo: false)

        // 1. Bundled first page delivers cur-50; loadMore uses cur-50 -> receives cur-100.
        await store.refreshWorkspaces()
        #expect(store.sessionsByWorkspace[workspaceJid]?.count == 50)
        #expect(await store.loadMoreSessions(workspaceJid: workspaceJid) == .loaded)
        #expect(store.sessionsByWorkspace[workspaceJid]?.count == 100)
        #expect(state.snapshot.count == 1)
        #expect(state.snapshot[0]["cursor"] == "cur-50")
        #expect(state.snapshot[0]["offset"] == nil)
        #expect(state.snapshot[0]["view"] == "list")

        // 2. Head refresh returns cur-50 again, but applyRefreshedSessionHead MUST preserve tail's cur-100.
        await store.refreshWorkspaces()
        #expect(store.sessionsByWorkspace[workspaceJid]?.count == 100)
        #expect(store.sessionPageStateByWorkspace[workspaceJid]?.nextCursor == "cur-100")

        // 3. Reject cur-100 with 400 -> single offset fallback finishes the remaining rows.
        state.resetQueries()
        state.setReject("cur-100")
        #expect(await store.loadMoreSessions(workspaceJid: workspaceJid) == .loaded)
        #expect(store.sessionsByWorkspace[workspaceJid]?.count == 130)
        #expect(!store.hasMoreSessions(in: workspaceJid))
        let fallbackQueries = state.snapshot
        #expect(fallbackQueries.count == 2)
        #expect(fallbackQueries[0]["cursor"] == "cur-100")
        #expect(fallbackQueries[0]["offset"] == nil)
        #expect(fallbackQueries[1]["cursor"] == nil)
        #expect(fallbackQueries[1]["offset"] == "98")
        #expect(fallbackQueries[1]["view"] == "list")
    }

    @Test("400 on a stale cursor during concurrent refresh retries with the refreshed cursor without clobbering it")
    func staleCursor400DuringConcurrentRefreshKeepsFreshCursor() async throws {
        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private var arrived: CheckedContinuation<Void, Never>?
            private var release: CheckedContinuation<Void, Never>?
            private var didArrive = false
            private var didRelease = false

            func signalArrived() {
                let c: CheckedContinuation<Void, Never>? = lock.withLock {
                    didArrive = true
                    let pending = arrived; arrived = nil; return pending
                }
                c?.resume()
            }
            func waitUntilArrived() async {
                await withCheckedContinuation { c in
                    let ready = lock.withLock {
                        if didArrive { return true }
                        arrived = c; return false
                    }
                    if ready { c.resume() }
                }
            }
            func waitUntilReleased() async {
                await withCheckedContinuation { c in
                    let ready = lock.withLock {
                        if didRelease { return true }
                        release = c; return false
                    }
                    if ready { c.resume() }
                }
            }
            func releaseNow() {
                let c: CheckedContinuation<Void, Never>? = lock.withLock {
                    didRelease = true
                    let pending = release; release = nil; return pending
                }
                c?.resume()
            }
        }

        final class CursorLog: @unchecked Sendable {
            private let lock = NSLock()
            private var values: [String?] = []
            func append(_ cursor: String?) { lock.withLock { values.append(cursor) } }
            var snapshot: [String?] { lock.withLock { values } }
        }

        let suite = "hc-cursor-race-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let all = Self.serverSessions(count: 80)
        let workspaceJid = Self.workspace
        let gate = Gate()
        let cursorLog = CursorLog()

        let stub = StubHTTPTransport { request in
            let url = try #require(request.url)
            guard url.path.hasSuffix("/agents") else {
                return StubHTTPTransport.response(for: request, status: 404, body: "{}")
            }
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let cursor = items.first { $0.name == "cursor" }?.value
            cursorLog.append(cursor)
            if cursor == "cur-old" {
                gate.signalArrived()
                await gate.waitUntilReleased()
                return StubHTTPTransport.response(for: request, status: 400, body: #"{"error":"Invalid cursor"}"#)
            }
            struct AgentsBody: Encodable { let agents: [SessionInfo]; let total: Int; let hasMore: Bool; let nextCursor: String? }
            let slice = Array(all.dropFirst(50))
            let data = try JSONEncoder().encode(AgentsBody(agents: slice, total: all.count, hasMore: false, nextCursor: nil))
            return StubHTTPTransport.response(for: request, status: 200, data: data)
        }

        let store = AppStore(
            keychain: PagingCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: stub,
            stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("hc-cursor-race-\(UUID().uuidString)"),
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: stub)
        store.connectionState = .connected(demo: false)
        store.applySessionWindow(
            workspaceJid: workspaceJid,
            sessions: Array(all.prefix(50)),
            state: SessionPageState(total: all.count, hasMore: true, nextCursor: "cur-old")
        )

        let loadTask = Task { await store.loadMoreSessions(workspaceJid: workspaceJid) }
        await gate.waitUntilArrived()

        // Concurrent refresh installs a fresh cursor and advances refreshEpoch while cur-old is still in flight.
        store.applyRefreshedSessionHead(
            workspaceJid: workspaceJid,
            head: Array(all.prefix(50)),
            state: SessionPageState(total: all.count, hasMore: true, nextCursor: "cur-fresh")
        )
        gate.releaseNow()

        let outcome = await loadTask.value
        #expect(outcome == .loaded)
        #expect(store.sessionsByWorkspace[workspaceJid]?.count == 80)
        #expect(cursorLog.snapshot == ["cur-old", "cur-fresh"])
    }

    @Test("Truncated terminal cursor page with total exceeding cumulative rows stays incomplete and falls back to offset")
    func truncatedTerminalCursorPageStaysIncompleteAndFallsBackToOffset() async throws {
        let suite = "hc-cursor-truncated-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let all = Self.serverSessions(count: 100)
        let workspaceJid = Self.workspace
        let stub = StubHTTPTransport { request in
            let url = try #require(request.url)
            guard url.path.hasSuffix("/agents") else {
                return StubHTTPTransport.response(for: request, status: 404, body: "{}")
            }
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let query = Dictionary(items.compactMap { item in item.value.map { (item.name, $0) } }, uniquingKeysWith: { _, latest in latest })
            struct AgentsBody: Encodable { let agents: [SessionInfo]; let total: Int; let hasMore: Bool; let nextCursor: String? }
            if query["cursor"] == "cur-50" {
                // Server reports hasMore=false with total=100 while returning only 40 rows (90 cumulative < 100).
                let slice = Array(all[50..<90])
                let data = try JSONEncoder().encode(AgentsBody(agents: slice, total: all.count, hasMore: false, nextCursor: nil))
                return StubHTTPTransport.response(for: request, status: 200, data: data)
            }
            let offset = query["offset"].flatMap(Int.init) ?? 0
            let slice = Array(all.dropFirst(offset).prefix(50))
            let hasMore = offset + slice.count < all.count
            let data = try JSONEncoder().encode(AgentsBody(agents: slice, total: all.count, hasMore: hasMore, nextCursor: nil))
            return StubHTTPTransport.response(for: request, status: 200, data: data)
        }

        let store = AppStore(
            keychain: PagingCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: stub,
            stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("hc-cursor-trunc-\(UUID().uuidString)"),
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://claw.example.com")!, sessionToken: "tok.sig", transport: stub)
        store.connectionState = .connected(demo: false)
        store.applySessionWindow(
            workspaceJid: workspaceJid,
            sessions: Array(all.prefix(50)),
            state: SessionPageState(total: all.count, hasMore: true, nextCursor: "cur-50")
        )

        #expect(await store.loadMoreSessions(workspaceJid: workspaceJid) == .loaded)
        #expect(store.sessionsByWorkspace[workspaceJid]?.count == 90)
        // Must NOT be marked complete and must preserve paging state without the broken cursor.
        #expect(!SessionPagingCoordinator.hasConfirmedCompleteSessionList(store: store, in: workspaceJid))
        #expect(store.hasMoreSessions(in: workspaceJid))
        #expect(store.sessionPageStateByWorkspace[workspaceJid]?.nextCursor == nil)

        // Subsequent load-more falls back to offset and reaches the remaining 10 sessions.
        #expect(await store.loadMoreSessions(workspaceJid: workspaceJid) == .loaded)
        #expect(store.sessionsByWorkspace[workspaceJid]?.count == 100)
        #expect(!store.hasMoreSessions(in: workspaceJid))
    }
}
