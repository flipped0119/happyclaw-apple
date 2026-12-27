import Foundation
import HappyClawChatUI
import HappyClawCore
import HappyClawDemo
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

private final class ColdStartRegressionCredentials: CredentialStoring, @unchecked Sendable {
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

private struct EmptyWorkItemsTransport: HTTPTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let url = request.url ?? URL(string: "https://claw.example.com")!
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        let body: String
        if url.path.contains("/work-items") {
            body = #"{"items":[]}"#
        } else {
            body = #"{}"#
        }
        return (Data(body.utf8), response)
    }
}

@Suite("Cold-start Date comparison regressions (Xcode 27.2 weak-import crash)")
@MainActor
struct ColdStartDateComparisonRegressionTests {
    @Test("hydrateStoreFromLocalStore merges overlapping read anchors across newer, equal, and older timestamps")
    func hydrateStoreFromLocalStoreMergesOverlappingReadAnchors() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("hc-date-anchor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let suite = "io.happyclaw.tests.date-anchor.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defer { defaults.removePersistentDomain(forName: suite) }

        let accountsRoot = tempRoot.appendingPathComponent("accounts", isDirectory: true)
        let account = try AccountIdentityKey(serverURL: "https://claw.example.com", userId: "alice")
        let localStore = try LocalStore.open(account: account, rootDirectory: accountsRoot)

        let keepNewerKey = "web:home#agent:s-keep-newer"
        let keepEqualKey = "web:home#agent:s-keep-equal"
        let overwriteOlderKey = "web:home#agent:s-overwrite-older"
        let sqliteOnlyKey = "web:home#agent:s-sqlite-only"

        let t1000 = Date(timeIntervalSinceReferenceDate: 1_000)
        let t1500 = Date(timeIntervalSinceReferenceDate: 1_500)
        let t2000 = Date(timeIntervalSinceReferenceDate: 2_000)
        let t2500 = Date(timeIntervalSinceReferenceDate: 2_500)
        let t3000 = Date(timeIntervalSinceReferenceDate: 3_000)
        let t4000 = Date(timeIntervalSinceReferenceDate: 4_000)

        try await localStore.writer.upsertSessions([
            LocalSessionRow(
                workspaceJid: "web:home",
                session: SessionInfo(id: "s-keep-newer", name: "Main", createdAt: "2026-12-09T00:00:00Z")
            )
        ])
        try await localStore.writer.setReadAnchor("msg-sqlite-old", for: keepNewerKey, updatedAt: t1000)
        try await localStore.writer.setReadAnchor("msg-sqlite-equal", for: keepEqualKey, updatedAt: t2000)
        try await localStore.writer.setReadAnchor("msg-sqlite-newer", for: overwriteOlderKey, updatedAt: t3000)
        try await localStore.writer.setReadAnchor("msg-sqlite-only", for: sqliteOnlyKey, updatedAt: t4000)

        let env = AppEnvironment(
            keychain: ColdStartRegressionCredentials(
                ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok")
            ),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: EmptyWorkItemsTransport(),
            stateCacheDirectory: tempRoot.appendingPathComponent("cache", isDirectory: true),
            outboxDirectory: tempRoot.appendingPathComponent("outbox", isDirectory: true),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )

        let (_, session) = env.replaceSession(
            reason: .switchAccount,
            state: .live,
            serverURL: "https://claw.example.com",
            username: "alice",
            localStore: localStore
        )

        // Seed overlapping in-memory anchors covering all three ordering cases (> / == / <).
        session.store.lastReadAnchorBySessionKey[keepNewerKey] = StoredReadAnchor(
            messageId: "msg-mem-newer",
            updatedAt: t1500
        )
        session.store.lastReadAnchorBySessionKey[keepEqualKey] = StoredReadAnchor(
            messageId: "msg-mem-equal",
            updatedAt: t2000
        )
        session.store.lastReadAnchorBySessionKey[overwriteOlderKey] = StoredReadAnchor(
            messageId: "msg-mem-older",
            updatedAt: t2500
        )

        let hydrated = await session.hydrateStoreFromLocalStore()
        #expect(hydrated)

        // Existing newer (>): preserved.
        #expect(session.store.lastReadAnchorBySessionKey[keepNewerKey]?.messageId == "msg-mem-newer")
        #expect(session.store.lastReadAnchorBySessionKey[keepNewerKey]?.updatedAt == t1500)
        // Existing equal (==): preserved (matching `>=` semantics).
        #expect(session.store.lastReadAnchorBySessionKey[keepEqualKey]?.messageId == "msg-mem-equal")
        #expect(session.store.lastReadAnchorBySessionKey[keepEqualKey]?.updatedAt == t2000)
        // Existing older (<): replaced by newer SQLite anchor.
        #expect(session.store.lastReadAnchorBySessionKey[overwriteOlderKey]?.messageId == "msg-sqlite-newer")
        #expect(session.store.lastReadAnchorBySessionKey[overwriteOlderKey]?.updatedAt == t3000)
        // SQLite-only anchor: hydrated.
        #expect(session.store.lastReadAnchorBySessionKey[sqliteOnlyKey]?.messageId == "msg-sqlite-only")
        #expect(session.store.lastReadAnchorBySessionKey[sqliteOnlyKey]?.updatedAt == t4000)

        await env.closeCurrentSession(reason: .switchAccount)?.value
    }

    @Test("sessionDelegations hides ended items at or before personWroteAt and keeps strictly newer ones")
    func sessionDelegationsBoundaryRespectsEndedAtOnOrBeforePersonWroteAt() throws {
        let personWroteAt = try #require(HCMultiTaskDelegationPolicy.parseISO8601("2026-12-06T10:00:00Z"))
        let endedBefore = WorkItem(
            id: "wi-before",
            title: "Before",
            status: "ended",
            origin: "delegated",
            originAgentId: "sess-main",
            endedAt: "2026-12-06T09:59:59Z",
            seq: 1
        )
        let endedEqual = WorkItem(
            id: "wi-equal",
            title: "Equal",
            status: "ended",
            origin: "delegated",
            originAgentId: "sess-main",
            endedAt: "2026-12-06T10:00:00Z",
            seq: 2
        )
        let endedAfter = WorkItem(
            id: "wi-after",
            title: "After",
            status: "ended",
            origin: "delegated",
            originAgentId: "sess-main",
            endedAt: "2026-12-06T10:00:01Z",
            seq: 3
        )

        let shown = HCMultiTaskDelegationPolicy.sessionDelegations(
            items: [endedBefore, endedEqual, endedAfter],
            sessionId: "sess-main",
            personWroteAt: personWroteAt
        )
        #expect(shown.map(\.id) == ["wi-after"])
    }

    @Test("loadWorkItemsForListedWorkers reports answered when workspace fetch completes at or after start")
    func loadWorkItemsForListedWorkersReportsAnsweredWhenLoadSucceeds() async throws {
        let suite = "io.happyclaw.tests.workitems-date.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defer { defaults.removePersistentDomain(forName: suite) }

        let env = AppEnvironment(
            keychain: ColdStartRegressionCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: EmptyWorkItemsTransport(),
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
        let client = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok",
            transport: EmptyWorkItemsTransport()
        )
        session.store.apiClient = client

        let answered = await session.loadWorkItemsForListedWorkers(workspaceJid: "web:home")
        #expect(answered)

        await env.closeCurrentSession(reason: .switchAccount)?.value
    }
}
