import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import Testing

/// Fake `GET /api/groups/:jid/agents?limit&offset` server.
private final class SessionPagingURLProtocol: URLProtocol, @unchecked Sendable {
    struct Server: Sendable {
        var sessions: [SessionInfo]
        /// Old servers ignore `limit`/`offset` and return every row without paging fields.
        var ignoresLimit = false
        var failPagesFromOffset: Int?
    }

    nonisolated(unsafe) static var server = Server(sessions: [])
    nonisolated(unsafe) static var requests: [(limit: Int?, offset: Int?)] = []
    static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.path.hasSuffix("/agents") else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let limit = items.first { $0.name == "limit" }?.value.flatMap(Int.init)
        let offset = items.first { $0.name == "offset" }?.value.flatMap(Int.init)
        let server = Self.lock.withLock {
            Self.requests.append((limit, offset))
            return Self.server
        }
        if let failFrom = server.failPagesFromOffset, (offset ?? 0) >= failFrom {
            respond(status: 500, body: Data(#"{"error":"boom"}"#.utf8))
            return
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
        respond(status: 200, body: body ?? Data())
    }

    private func respond(status: Int, body: Data) {
        guard let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"]) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

private final class PagingCredentialStore: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@Suite("Session list server paging", .serialized)
@MainActor
struct SessionPagingTests {
    private static let workspace = "web:home"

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

    private func makeStore(server: SessionPagingURLProtocol.Server) throws -> (AppStore, () -> Void) {
        SessionPagingURLProtocol.lock.withLock {
            SessionPagingURLProtocol.server = server
            SessionPagingURLProtocol.requests = []
        }
        let suite = "io.happyclaw.tests.paging.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SessionPagingURLProtocol.self]
        let session = URLSession(configuration: config)
        let store = AppStore(
            keychain: PagingCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), urlSession: session,
            autoRestore: false, enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            session: session
        )
        return (store, { defaults.removePersistentDomain(forName: suite) })
    }

    private func requests() -> [(limit: Int?, offset: Int?)] {
        SessionPagingURLProtocol.lock.withLock { SessionPagingURLProtocol.requests }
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
        SessionPagingURLProtocol.lock.withLock {
            let fresh = SessionInfo(id: "new", name: "New", createdAt: "2026-07-01T00:00:00Z", lastActiveAt: "2026-07-01T00:00:00Z")
            SessionPagingURLProtocol.server.sessions.insert(fresh, at: 0)
        }
        await store.refreshSessions(workspaceJid: Self.workspace)
        let list = try #require(store.sessionsByWorkspace[Self.workspace])
        #expect(list.count >= 98)
        #expect(list.first?.id == "new")
        #expect(Set(list.map(\.id)).count == list.count)
        #expect(store.sessionTotal(in: Self.workspace) == 131)
        #expect(store.hasMoreSessions(in: Self.workspace))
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

    @Test("Search loads every remaining page; a failing page reports an error and keeps rows")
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
}
