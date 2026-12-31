import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures

@MainActor
struct MessagePageRefreshTests {
    private let key = "web:w#agent:a"
    private let clock = LockedBox(Date(timeIntervalSince1970: 1_800_000_000))
    private let requests = LockedBox<[String]>([])
    private let transport = StubHTTPTransport()

    private nonisolated static func row(_ session: String, _ sequence: Int) -> ChatMessage {
        ChatMessage(id: "\(session)-\(sequence)", chatJid: "web:w#agent:\(session)", sender: "u",
                    senderName: "User", content: "row \(sequence)",
                    timestamp: "2026-12-01T00:00:\(String(format: "%02d", sequence))Z",
                    isFromMe: false, ingestSequence: sequence)
    }

    private struct Page: Encodable {
        let messages: [ChatMessage]
        let hasMore: Bool?
        var hasMoreAfter: Bool? = nil
    }

    private func makeStore(cacheRoot: URL? = nil) throws -> AppStore {
        let defaults = try #require(TestDefaults.suite(named: "page-refresh-\(UUID().uuidString)"))
        let store = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport, stateCacheDirectory: cacheRoot, now: { [clock] in clock.value }, autoRestore: false, enableWebSocket: false,
            enableMessageDiskCache: false, persistsSessionState: cacheRoot != nil
        )
        let url = try #require(URL(string: "https://example.invalid"))
        store.apiClient = store.makeAPIClient(baseURL: url, sessionToken: "test", enableResponseCache: false)
        return store
    }

    enum DeltaResponse: Sendable, CaseIterable { case full, ignored, malformed }

    private func serve(
        latest: Int = 1, hydrate: Bool = false, delta: DeltaResponse? = nil,
        deltaPage: (@Sendable (Int) throws -> Page)? = nil
    ) {
        transport.handler = { [requests] request in
            guard let url = request.url else { throw URLError(.badURL) }
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
            let page: Page
            if url.path.hasSuffix("/hydrate") {
                guard hydrate else { return StubHTTPTransport.response(for: request, status: 404, body: "{}") }
                page = Page(messages: [Self.row("a", latest)], hasMore: true)
            } else if url.path.hasSuffix("/messages") {
                let session = value("agentId") ?? "missing"
                if let cursor = value("afterSequence").flatMap(Int.init) {
                    requests.withLock { $0.append("\(session) after \(cursor) limit \(value("limit") ?? "")") }
                    switch delta {
                    case .full:
                        page = Page(messages: (1...50).map { Self.row(session, cursor + $0) }, hasMore: nil)
                    case .ignored:
                        page = Page(messages: [Self.row(session, cursor + 1)], hasMore: false)
                    case .malformed:
                        return StubHTTPTransport.response(for: request, body: "{}")
                    case nil:
                        page = try deltaPage?(cursor) ?? Page(messages: [Self.row(session, cursor + 1)], hasMore: nil)
                    }
                } else if let before = value("beforeSequence") {
                    requests.withLock { $0.append("\(session) before \(before)") }
                    page = Page(messages: [Self.row(session, 2)], hasMore: false)
                } else {
                    requests.withLock { $0.append("\(session) latest") }
                    page = Page(messages: latest == 0 ? [] : [Self.row(session, latest)], hasMore: true)
                }
            } else {
                return StubHTTPTransport.response(for: request, body: "{}")
            }
            return StubHTTPTransport.response(for: request, data: try JSONEncoder().encode(page))
        }
    }

    @Test func switchingBackUsesDeltaWithoutExtendingWindow() async throws {
        let store = try makeStore()
        serve()
        let start = clock.value
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        #expect(store.sharedData.threadLedger.lastFullPageAtBySessionKey[key] == start)
        await store.selectSession(workspaceJid: "web:w", sessionId: "b")
        clock.value = start.addingTimeInterval(599)
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        #expect(requests.value == ["a latest", "b latest", "a after 1 limit 50"])
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["a-1", "a-2"])
        #expect(store.hasMoreMessagesBySessionKey[key] == true)
        #expect(store.sharedData.threadLedger.lastFullPageAtBySessionKey[key] == start)

        clock.value = start.addingTimeInterval(601)
        serve(latest: 3)
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        #expect(requests.value.last == "a latest")
        #expect(requests.value.count == 4)
        #expect(store.sharedData.threadLedger.lastFullPageAtBySessionKey[key] == clock.value)
    }

    @Test(arguments: DeltaResponse.allCases)
    func unsafeDeltaFetchesLatest(_ response: DeltaResponse) async throws {
        let store = try makeStore()
        serve()
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        clock.value = clock.value.addingTimeInterval(1)
        serve(latest: 5, delta: response)
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        #expect(requests.value == ["a latest", "a after 1 limit 50", "a latest"])
        #expect(store.messagesBySessionKey[key]?.last?.id == "a-5")
        #expect(store.sharedData.threadLedger.lastFullPageAtBySessionKey[key] == clock.value)
    }

    @Test func fullDeltaWithExplicitEndDoesNotFetchLatest() async throws {
        let store = try makeStore()
        serve { _ in
            Page(messages: (2...51).map { Self.row("a", $0) }, hasMore: nil, hasMoreAfter: false)
        }
        let start = clock.value
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        clock.value = start.addingTimeInterval(1)
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        #expect(requests.value == ["a latest", "a after 1 limit 50"])
        #expect(store.messagesBySessionKey[key]?.compactMap(\.ingestSequence) == Array(1...51))
        #expect(store.hasMoreMessagesBySessionKey[key] == true)
        #expect(store.sharedData.threadLedger.lastFullPageAtBySessionKey[key] == start)
    }

    @Test func pagedDeltaCommitsEveryPage() async throws {
        let store = try makeStore()
        let account = try AccountIdentityKey(serverURL: "https://example.invalid", userId: "u")
        let local = try LocalStore.openInMemory(account: account)
        defer { try? local.close() }
        await store.activeEventRouter.attach(localStore: local)
        serve { cursor in
            Page(messages: [Self.row("a", cursor + 2), Self.row("a", cursor + 1)],
                 hasMore: nil, hasMoreAfter: cursor < 5)
        }
        let start = clock.value
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        clock.value = start.addingTimeInterval(1)
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        await store.activeEventRouter.drainPendingWrites()
        #expect(requests.value == ["a latest", "a after 1 limit 50", "a after 3 limit 50", "a after 5 limit 50"])
        let ids = (1...7).map { "a-\($0)" }
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ids)
        #expect(try await local.reader.fetchMessages(sessionKey: key).map(\.id).sorted() == ids)
        #expect(store.sharedData.threadLedger.lastFullPageAtBySessionKey[key] == start)
    }

    enum IncompleteDelta: CaseIterable, Sendable { case tooMany, empty, stalled, secondPageFailed }

    @Test(arguments: IncompleteDelta.allCases)
    func incompleteDeltaFallsBackToLatest(_ scenario: IncompleteDelta) async throws {
        let store = try makeStore()
        serve()
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        clock.value = clock.value.addingTimeInterval(1)
        serve(latest: 9) { cursor in
            if scenario == .secondPageFailed && cursor == 2 { throw URLError(.badServerResponse) }
            let next = scenario == .stalled ? cursor : cursor + 1
            return Page(messages: scenario == .empty ? [] : [Self.row("a", next)], hasMore: nil, hasMoreAfter: true)
        }
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        let count = switch scenario {
        case .tooMany: 4
        case .secondPageFailed: 2
        case .empty, .stalled: 1
        }
        let attempts = (1...count).map { "a after \($0) limit 50" }
        #expect(requests.value == ["a latest"] + attempts + ["a latest"])
        #expect(store.messagesBySessionKey[key]?.last?.id == "a-9")
        #expect(store.sharedData.threadLedger.lastFullPageAtBySessionKey[key] == clock.value)
    }

    @Test func cancelledSecondPageDoesNotFetchLatest() async throws {
        let store = try makeStore()
        serve { cursor in
            if cursor == 2 { throw CancellationError() }
            return Page(messages: [Self.row("a", 2)], hasMore: nil, hasMoreAfter: true)
        }
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        let refresh = MessagePageRefresh(store: store, key: key)
        let client = try #require(store.apiClient)
        await #expect(throws: CancellationError.self) {
            _ = try await refresh.fetch(client: client, workspaceJid: "web:w", sessionId: "a")
        }
        #expect(requests.value == ["a latest", "a after 1 limit 50", "a after 2 limit 50"])
    }

    @Test func taskCancelledDuringDeltaDiscardsResponse() async throws {
        let store = try makeStore()
        serve()
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        let refresh = MessagePageRefresh(store: store, key: key)
        let client = try #require(store.apiClient)
        let pending = LockedBox<Task<MessagePageRefresh.Result, any Error>?>(nil)
        serve { _ in
            pending.value?.cancel()
            return Page(messages: [Self.row("a", 2)], hasMore: nil, hasMoreAfter: false)
        }
        // The main actor installs the handle before the fetch can start.
        let task = Task { @MainActor in
            try await refresh.fetch(client: client, workspaceJid: "web:w", sessionId: "a")
        }
        pending.value = task
        defer { pending.value = nil }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(requests.value == ["a latest", "a after 1 limit 50"])
    }

    @Test func placeholdersEmptyRowsAndHistoryResetRequireLatest() async throws {
        let store = try makeStore()
        serve()
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        store.cachePlaceholderIdsBySessionKey[key] = ["a-1"]
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        #expect(store.cachePlaceholderIdsBySessionKey[key] == nil)
        store.messagesBySessionKey[key] = []
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        await store.clearActiveHistory(sessionKey: key)
        #expect(store.sharedData.threadLedger.lastFullPageAtBySessionKey[key] == nil)
        store.messagesBySessionKey[key] = [Self.row("a", 2)]
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        #expect(requests.value == Array(repeating: "a latest", count: 4))
    }

    @Test func hydrationAndResumeShareClockAndRejectStalePages() async throws {
        let store = try makeStore()
        serve(hydrate: true)
        let start = clock.value
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        #expect(requests.value.isEmpty)
        #expect(store.sharedData.threadLedger.lastFullPageAtBySessionKey[key] == start)
        let old = store.sharedData.threadLedger.beginFetch(for: key, at: start)
        clock.value = start.addingTimeInterval(5)
        await AppStoreSyncExecutor(store: store).resync(domains: [.messages], visibleSessionKeys: [key], resumeID: UUID())
        #expect(requests.value == ["a after 1 limit 50"])
        store.reconcileLatestMessagesPage(fresh: [Self.row("a", 3)], hasMore: false, for: key, ticket: old)
        #expect(store.sharedData.threadLedger.lastFullPageAtBySessionKey[key] == start)
        store.sharedData.threadLedger.reset()
        #expect(store.sharedData.threadLedger.lastFullPageAtBySessionKey.isEmpty)
    }

    @Test(arguments: [false, true])
    func inFlightDeltaCannotWriteAcrossUserReset(resync: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try makeStore(cacheRoot: root)
        store.identityNamespace = "same-login"
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "old", username: "alex"))
        serve()
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        #expect(store.messagesBySessionKey[key]?.map(\.id) == ["a-1"])

        // Attach an empty destination after seeding the old user's delta base.
        let account = try AccountIdentityKey(serverURL: "https://example.invalid", userId: "new")
        let local = try LocalStore.openInMemory(account: account)
        defer { try? local.close() }
        await store.activeEventRouter.attach(localStore: local)
        let epoch = store.sharedData.messageCacheUserEpoch
        let client = try #require(store.apiClient)
        let scopeID = store.taskScope.id
        let respond = try #require(transport.handler)
        transport.handler = { [weak store] request in
            let response = try await respond(request)
            if request.url?.query?.contains("afterSequence=") == true {
                // The old response is ready, but the caller has not yet resumed.
                await store?.reconcileAuthenticatedAccountUser(UserPublic(id: "new", username: "alex"))
            }
            return response
        }
        if resync {
            await AppStoreSyncExecutor(store: store).resync(
                domains: [.messages], visibleSessionKeys: [key], resumeID: UUID()
            )
        } else {
            await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        }
        await store.activeEventRouter.drainPendingWrites()
        #expect(requests.value == ["a latest", "a after 1 limit 50"])
        #expect(store.sharedData.messageCacheUserEpoch == epoch + 1)
        #expect(store.apiClient === client)
        #expect(store.taskScope.id == scopeID)
        #expect(store.messagesBySessionKey[key] == nil)
        #expect(store.sharedData.threadLedger.appliedFetchSeq(for: key) == 0)
        #expect(store.sharedData.threadLedger.lastFullPageAtBySessionKey[key] == nil)
        #expect(try await local.reader.fetchMessages(sessionKey: key).isEmpty)
    }

    @Test func deltaDoesNotClaimCoverageAcrossAnOlderHole() async throws {
        let store = try makeStore()
        let account = try AccountIdentityKey(serverURL: "https://example.invalid", userId: "u")
        let local = try LocalStore.openInMemory(account: account)
        defer { try? local.close() }
        let router = store.activeEventRouter
        await router.attach(localStore: local)
        serve()
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        let third = Self.row("a", 3)
        try await router.commitMessagesPage(sessionKey: key, messages: [third])
        store.messagesBySessionKey[key, default: []].append(third)
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        await router.drainPendingWrites()
        #expect(requests.value == ["a latest", "a after 3 limit 50"])
        #expect(try await local.reader.fetchMessages(sessionKey: key).map(\.id).sorted() == ["a-1", "a-3", "a-4"])
        #expect(try await local.reader.fetchGaps(sessionKey: key).map(\.fromSeq) == [2])
    }

    @Test func identityAndCacheResetsDiscardPriorWindow() async throws {
        let store = try makeStore()
        serve()
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        store.identityNamespace = "another-account"
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        store.resetSessionPaging()
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        #expect(requests.value == Array(repeating: "a latest", count: 3))
    }

    enum HoleReset: CaseIterable, Sendable { case userAndRouter, userOnly, routerOnly }

    @Test(arguments: HoleReset.allCases)
    func inFlightHoleCannotWriteAcrossUserReset(_ reset: HoleReset) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try makeStore(cacheRoot: root)
        store.identityNamespace = "same-login"
        store.reconcileAuthenticatedAccountUser(UserPublic(id: "old", username: "alex"))
        let epoch = store.sharedData.messageCacheUserEpoch
        let old = try LocalStore.openInMemory(account: AccountIdentityKey(serverURL: "https://example.invalid", userId: "old"))
        defer { try? old.close() }
        let new = try LocalStore.openInMemory(account: AccountIdentityKey(serverURL: "https://example.invalid", userId: "new"))
        defer { try? new.close() }
        let router = store.activeEventRouter
        await router.attach(localStore: old)
        try await router.commitMessagesPage(sessionKey: key, messages: [Self.row("a", 1)])
        serve(latest: 3)
        let respond = try #require(transport.handler)
        // Standalone stores have no AccountSession. Exercise both reset steps together
        // and independently so one check cannot mask a missing check in the other layer.
        let resetDuringFetch: @MainActor @Sendable () -> Void = { [weak store] in
            if reset != .routerOnly {
                store?.reconcileAuthenticatedAccountUser(UserPublic(id: "new", username: "alex"))
            }
            if reset != .userOnly {
                _ = router.resetForAccountUserChange(temporaryStore: new)
                router.beginResyncBuffering(targetCursor: 20)
            }
        }
        transport.handler = { request in
            let response = try await respond(request)
            if request.url?.query?.contains("beforeSequence=3") == true {
                await resetDuringFetch()
            }
            return response
        }
        router.beginResyncBuffering(targetCursor: 10)
        await AppStoreSyncExecutor(store: store).resync(
            domains: [.messages], visibleSessionKeys: [key], resumeID: UUID()
        )
        await router.drainPendingWrites()
        #expect(requests.value == ["a latest", "a before 3"])
        #expect(store.sharedData.messageCacheUserEpoch == epoch + (reset == .routerOnly ? 0 : 1))
        #expect(try await old.reader.fetchMessages(sessionKey: key).map(\.id).sorted() == ["a-1", "a-3"])
        #expect(try await new.reader.fetchMessages(sessionKey: key).isEmpty)
        #expect(try await new.reader.fetchCoverage(sessionKey: key).isEmpty)
        #expect(try await new.reader.fetchSyncState().cursor == nil)
        #expect(router.cursor == 0)
        #expect(router.isBufferingForResync == (reset != .userOnly))
        router.abortResyncBuffering()
    }

    @Test func gapSharesLatestPerSessionFillsOlderHoleAndReplaysBuffer() async throws {
        let store = try makeStore()
        let other = "web:w#agent:b"
        let router = store.activeEventRouter
        let account = try AccountIdentityKey(serverURL: "https://example.invalid", userId: "u")
        let local = try LocalStore.openInMemory(account: account)
        defer { try? local.close() }
        await router.attach(localStore: local)
        serve()
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        await router.drainPendingWrites()
        requests.value = []
        clock.value = clock.value.addingTimeInterval(10)
        serve(latest: 3)
        router.beginResyncBuffering(targetCursor: 10)
        for sequence in 3...4 {
            let event = HappyClawSocketEvent.newMessage(chatJid: key, message: Self.row("a", sequence))
            _ = try await router.route(frame: SequencedSocketFrame(seq: Int64(sequence + 8), event: event))
        }
        #expect(router.bufferedFrameCount == 2)
        await AppStoreSyncExecutor(store: store).resync(
            domains: [.messages], visibleSessionKeys: [key, other], resumeID: UUID()
        )
        await router.drainPendingWrites()
        #expect(requests.value.sorted() == ["a before 3", "a latest", "b latest"])
        #expect(!router.isBufferingForResync)
        #expect(router.bufferedFrameCount == 0)
        #expect(router.cursor == 12)
        #expect(try await local.reader.fetchSyncState().cursor == 12)
        #expect(try await local.reader.fetchGaps(sessionKey: key).isEmpty)
        #expect(try await local.reader.fetchMessages(sessionKey: key).map(\.id).sorted() == ["a-1", "a-2", "a-3", "a-4"])
        #expect(store.messagesBySessionKey[key]?.suffix(2).map(\.id) == ["a-3", "a-4"])
        #expect(store.messagesBySessionKey[key]?.filter { $0.id == "a-3" }.count == 1)
        #expect(store.messagesBySessionKey[other]?.map(\.id) == ["b-3"])
        #expect(store.sharedData.threadLedger.lastFullPageAtBySessionKey[key] == clock.value)
        await store.selectSession(workspaceJid: "web:w", sessionId: "b")
        #expect(requests.value.last == "b after 3 limit 50")
        await router.drainPendingWrites()
    }

    @Test func emptyLatestIsReusedAndDoesNotRestartWindow() async throws {
        let store = try makeStore()
        serve(latest: 0)
        let router = store.activeEventRouter
        router.beginResyncBuffering(targetCursor: 7)
        let executor = AppStoreSyncExecutor(store: store)
        await executor.resync(domains: [.messages], visibleSessionKeys: [key], resumeID: UUID())
        #expect(requests.value == ["a latest"])
        #expect(router.cursor == 7)
        #expect(store.sharedData.threadLedger.lastFullPageAtBySessionKey[key] == nil)

        router.beginResyncBuffering(targetCursor: 9)
        await executor.resync(domains: [], visibleSessionKeys: [key], resumeID: UUID())
        #expect(requests.value == ["a latest", "a latest"])
        #expect(router.cursor == 9)
    }

    @Test func gapBackfillReusedLatestAndHolePagesFilterTombstonedRows() async throws {
        let store = try makeStore()
        let router = store.activeEventRouter
        let account = try AccountIdentityKey(serverURL: "https://example.invalid", userId: "u")
        let local = try LocalStore.openInMemory(account: account)
        defer { try? local.close() }
        await router.attach(localStore: local)
        // Seed local store with a-1 and a gap before a-3 so resync pulls latest (a-3) and hole (a-2).
        serve()
        await store.selectSession(workspaceJid: "web:w", sessionId: "a")
        await router.drainPendingWrites()
        requests.value = []
        clock.value = clock.value.addingTimeInterval(10)

        // Tombstone both a-2 (hole page) and a-3 (reused latest page) before resync commits backfill.
        store.sharedData.threadLedger.addTombstone("a-2", for: key, at: clock.value)
        store.sharedData.threadLedger.addTombstone("a-3", for: key, at: clock.value)
        serve(latest: 3)
        router.beginResyncBuffering(targetCursor: 10)
        await AppStoreSyncExecutor(store: store).resync(
            domains: [.messages], visibleSessionKeys: [key], resumeID: UUID()
        )
        await router.drainPendingWrites()
        #expect(requests.value.sorted() == ["a before 3", "a latest"])
        let storedIds = try await local.reader.fetchMessages(sessionKey: key).map(\.id)
        #expect(!storedIds.contains("a-2"))
        #expect(!storedIds.contains("a-3"))
        #expect(storedIds.contains("a-1"))
    }
}
