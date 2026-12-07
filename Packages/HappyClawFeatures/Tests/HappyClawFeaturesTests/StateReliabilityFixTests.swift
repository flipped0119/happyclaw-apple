import Foundation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

private final class StateReliabilityCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var credentials: ServerCredentials?

    init(_ initial: ServerCredentials? = nil) {
        self.credentials = initial
    }

    func save(_ credentials: ServerCredentials) throws {
        lock.withLock { self.credentials = credentials }
    }

    func load() -> ServerCredentials? {
        lock.withLock { credentials }
    }

    func clear() {
        lock.withLock { credentials = nil }
    }
}

private final class StateReliabilityURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) async throws -> (Int, String))?
    private var loadingTask: Task<Void, Never>?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let req = request
        loadingTask = Task { @Sendable [self, req] in
            do {
                let (status, body): (Int, String)
                if let handler = Self.handler {
                    (status, body) = try await handler(req)
                } else {
                    (status, body) = (200, "{}")
                }
                guard !Task.isCancelled else { return }
                if let url = req.url,
                   let response = HTTPURLResponse(
                       url: url,
                       statusCode: status,
                       httpVersion: "HTTP/1.1",
                       headerFields: ["Content-Type": "application/json"]
                   ) {
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                }
                client?.urlProtocol(self, didLoad: Data(body.utf8))
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                guard !Task.isCancelled else { return }
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {
        loadingTask?.cancel()
    }
}

private actor StateAsyncGate {
    private var released = false
    private var arrivedCount = 0
    private var arrivalWaiters: [(target: Int, cont: CheckedContinuation<Void, Never>)] = []
    private var releaseWaiters: [CheckedContinuation<Void, Never>] = []

    func arriveAndWait() async {
        arrivedCount += 1
        let ready = arrivalWaiters.filter { arrivedCount >= $0.target }
        arrivalWaiters.removeAll { arrivedCount >= $0.target }
        for entry in ready {
            entry.cont.resume()
        }
        guard !released else { return }
        await withCheckedContinuation { cont in
            if released {
                cont.resume()
            } else {
                releaseWaiters.append(cont)
            }
        }
    }

    func waitForArrivals(_ target: Int) async {
        guard arrivedCount < target else { return }
        await withCheckedContinuation { cont in
            if arrivedCount >= target {
                cont.resume()
            } else {
                arrivalWaiters.append((target, cont))
            }
        }
    }

    func release() {
        released = true
        let pending = releaseWaiters
        releaseWaiters.removeAll()
        for cont in pending {
            cont.resume()
        }
    }
}

@Suite("AppStore State Reliability Fixes", .serialized)
@MainActor
struct StateReliabilityFixTests {
    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suite = "io.happyclaw.state.reliability.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        return (defaults, suite)
    }

    private func makeMockSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StateReliabilityURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeTempDir(_ prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("Offline cold start with cached workspaces recovers currentUser and WebSocket on reconnect and handles 401 cleanly")
    func offlineColdStartRecoversUserAndWebSocket() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheRoot = try makeTempDir("hc-offline-bootstrap")
        defer {
            StateReliabilityURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheRoot)
        }

        let serverURL = "http://127.0.0.1:1"
        let creds = ServerCredentials(
            serverURL: serverURL,
            username: "alice",
            sessionToken: "cookie:happyclaw_session=offline-tok"
        )
        let ns = AppStore.namespace(serverURL: serverURL, username: "alice")
        let identityCacheDir = cacheRoot.appendingPathComponent(ns, isDirectory: true)
        try FileManager.default.createDirectory(at: identityCacheDir, withIntermediateDirectories: true)

        let cachedWorkspace = WorkspaceGroup(jid: "web:home", name: "Cached Home", folder: "main", isHome: true, isMyHome: true)
        let cachedSession = SessionInfo(id: "s1", name: "主对话", createdAt: "2026-12-07T00:00:00Z")
        HCStateCache.saveIfChanged("workspaces", value: [cachedWorkspace], in: identityCacheDir)
        HCStateCache.saveIfChanged("sessions_by_workspace", value: ["web:home": [cachedSession]], in: identityCacheDir)
        HCStateCache.flush()

        let keychain = StateReliabilityCredentialStore(creds)
        let store = AppStore(
            keychain: keychain,
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            stateCacheDirectory: cacheRoot,
            autoRestore: false,
            enableWebSocket: true
        )

        // 1. Offline cold start paints cached workspace but leaves currentUser == nil & wsClient == nil.
        StateReliabilityURLProtocol.handler = { _ in
            throw URLError(.notConnectedToInternet)
        }
        await store.restoreSavedSessionNow()
        #expect(store.connectionState == .connected(demo: false))
        #expect(store.workspaces.map(\.name) == ["Cached Home"])
        #expect(store.currentUser == nil)
        #expect(store.wsClient == nil)
        #expect(store.isLiveBootstrapPending == true)

        // 2. Network returns -> handleNetworkPathRestored completes deferred client.me() + WebSocket bootstrap.
        let lock = NSLock()
        nonisolated(unsafe) var meHits = 0
        StateReliabilityURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path == "/api/auth/me" {
                lock.withLock { meHits += 1 }
                return (200, #"{"user":{"id":"u-alice","username":"alice","display_name":"Alice","role":"admin","status":"active"}}"#)
            }
            if path == "/api/groups" {
                return (200, #"{"groups":{"web:home":{"name":"Live Home","folder":"main","is_my_home":true}}}"#)
            }
            if path == "/api/groups/web:home/agents" {
                return (200, #"{"agents":[{"id":"s1","name":"主对话","status":"idle","created_at":"2026-12-07T00:00:00Z"}]}"#)
            }
            if path == "/api/groups/web:home/messages" {
                return (200, #"{"messages":[],"hasMore":false}"#)
            }
            if path == "/api/groups/web:home/follow-ups" {
                return (200, #"{"items":[]}"#)
            }
            return (200, "{}")
        }

        await store.handleNetworkPathRestored()
        #expect(lock.withLock { meHits } == 1)
        #expect(store.currentUser?.username == "alice")
        #expect(store.wsClient != nil)
        #expect(store.isLiveBootstrapPending == false)
        #expect(store.chatError == nil)
        #expect(store.workspaces.first?.name == "Live Home")

        await store.signOut()
        let signedOut = store.currentOwner
        #expect(signedOut.wsClient == nil)

        // 3. Offline cold start followed by 401 on recovery retires credentials while keeping authError.
        let keychain2 = StateReliabilityCredentialStore(creds)
        let store2 = AppStore(
            keychain: keychain2,
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            stateCacheDirectory: cacheRoot,
            autoRestore: false,
            enableWebSocket: true
        )
        HCStateCache.saveIfChanged("workspaces", value: [cachedWorkspace], in: identityCacheDir)
        HCStateCache.flush()

        StateReliabilityURLProtocol.handler = { _ in
            throw URLError(.notConnectedToInternet)
        }
        await store2.restoreSavedSessionNow()
        #expect(store2.connectionState == .connected(demo: false))
        #expect(store2.isLiveBootstrapPending == true)

        StateReliabilityURLProtocol.handler = { req in
            if req.url?.path == "/api/auth/me" {
                return (401, #"{"error":"Unauthorized"}"#)
            }
            return (200, "{}")
        }
        await store2.reconnectChat()
        let expired = store2.currentOwner
        #expect(expired.connectionState == .signedOut)
        #expect(keychain2.load() == nil)
        #expect(expired.authError != nil)
    }

    @Test("restoreSavedSession transitions synchronously to .authenticating when credentials exist and cache is empty")
    func restoreSavedSessionSetsAuthenticatingSynchronously() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let cacheRoot = try makeTempDir("hc-sync-auth")
        let gate = StateAsyncGate()
        defer {
            Task { await gate.release() }
            StateReliabilityURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cacheRoot)
        }

        StateReliabilityURLProtocol.handler = { req in
            await gate.arriveAndWait()
            if req.url?.path == "/api/auth/me" {
                return (200, #"{"user":{"id":"u1","username":"alice","role":"admin","status":"active"}}"#)
            }
            return (200, #"{"groups":{}}"#)
        }

        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok.sig")
        let store = AppStore(
            keychain: StateReliabilityCredentialStore(creds),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            stateCacheDirectory: cacheRoot,
            autoRestore: false,
            enableWebSocket: false
        )
        #expect(store.connectionState == .signedOut)

        store.restoreSavedSession()
        // Synchronous check before any suspension point.
        #expect(store.connectionState == .authenticating)

        await gate.release()
        await store.signOut()
    }

    @Test("reconcileIncomingMessage never falls back on non-matching clientMessageId, empty content, or other sender")
    func reconcileIncomingMessageGuardsFallbackMatching() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            keychain: StateReliabilityCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.currentUser = UserPublic(id: "u-alice", username: "alice")
        let key = "web:home#agent:s1"

        // 1. Non-matching non-empty clientMessageId must NOT acknowledge an in-flight pending item with the same text.
        let pendingText = PendingOutgoingMessage(
            id: "cid-local-1",
            sessionKey: key,
            content: "hello",
            attachments: [],
            mode: .queue,
            timestamp: "2026-12-07T01:00:00Z",
            isSending: true
        )
        store.pendingOutgoing[pendingText.id] = pendingText

        let foreignClientIdEcho = ChatMessage(
            id: "srv-1",
            chatJid: key,
            sender: "u-alice",
            senderName: "Alice",
            content: "hello",
            timestamp: "2026-12-07T01:00:01Z",
            isFromMe: false,
            clientMessageId: "cid-other-device"
        )
        store.reconcileIncomingMessage(foreignClientIdEcho, in: key)
        #expect(store.pendingOutgoing["cid-local-1"] != nil)

        // 2. Different sender with nil clientMessageId and identical content must NOT acknowledge Alice's pending item.
        let otherSenderEcho = ChatMessage(
            id: "srv-2",
            chatJid: key,
            sender: "u-bob",
            senderName: "Bob",
            content: "hello",
            timestamp: "2026-12-07T01:00:02Z",
            isFromMe: false,
            clientMessageId: nil
        )
        store.reconcileIncomingMessage(otherSenderEcho, in: key)
        #expect(store.pendingOutgoing["cid-local-1"] != nil)

        // 3. Empty content (e.g., image-only message) with nil clientMessageId must NOT content-match another empty pending send.
        let pendingImageOnly = PendingOutgoingMessage(
            id: "cid-img-1",
            sessionKey: key,
            content: "",
            attachments: [OutgoingImageAttachment(id: "a1", data: "QUFB")],
            mode: .queue,
            timestamp: "2026-12-07T01:00:03Z",
            isSending: true
        )
        store.pendingOutgoing[pendingImageOnly.id] = pendingImageOnly
        let emptyEcho = ChatMessage(
            id: "srv-3",
            chatJid: key,
            sender: "u-alice",
            senderName: "Alice",
            content: "",
            timestamp: "2026-12-07T01:00:04Z",
            isFromMe: false,
            clientMessageId: nil
        )
        store.reconcileIncomingMessage(emptyEcho, in: key)
        #expect(store.pendingOutgoing["cid-img-1"] != nil)

        // 4. Exact clientMessageId DOES acknowledge the matching image-only pending entry.
        let exactImageEcho = ChatMessage(
            id: "srv-4",
            chatJid: key,
            sender: "u-alice",
            senderName: "Alice",
            content: "",
            timestamp: "2026-12-07T01:00:05Z",
            isFromMe: false,
            clientMessageId: "cid-img-1"
        )
        store.reconcileIncomingMessage(exactImageEcho, in: key)
        #expect(store.pendingOutgoing["cid-img-1"] == nil)

        // 5. Same sender + non-empty content + nil clientMessageId DOES acknowledge legacy server echoes.
        let legacySameSenderEcho = ChatMessage(
            id: "srv-5",
            chatJid: key,
            sender: "u-alice",
            senderName: "Alice",
            content: "hello",
            timestamp: "2026-12-07T01:00:06Z",
            isFromMe: false,
            clientMessageId: nil
        )
        store.reconcileIncomingMessage(legacySameSenderEcho, in: key)
        #expect(store.pendingOutgoing["cid-local-1"] == nil)
    }

    @Test("applyRefreshedSessionHead clears paging state when merged tail covers server total and preserves hasMore when partial")
    func applyRefreshedSessionHeadReconcilesPagingState() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            keychain: StateReliabilityCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        let ws = "web:home"

        func makeSessions(count: Int) -> [SessionInfo] {
            let formatter = ISO8601DateFormatter()
            let base = Date(timeIntervalSince1970: 1_800_000_000)
            return (0 ..< count).map { idx in
                let ts = formatter.string(from: base.addingTimeInterval(Double(-idx * 60)))
                return SessionInfo(id: "s\(idx)", name: "Session \(idx)", createdAt: ts, lastActiveAt: ts)
            }
        }

        // 1. User paged to all 60 sessions; head refresh fetches first 50 with total=60, hasMore=true.
        //    Merged list still has all 60 -> paging state MUST stay complete (hasMore == false).
        let all60 = makeSessions(count: 60)
        store.applySessionWindow(
            workspaceJid: ws,
            sessions: Array(all60.prefix(50)),
            state: SessionPageState(total: 60, hasMore: true)
        )
        store.applySessionWindow(workspaceJid: ws, sessions: all60, state: nil)
        #expect(store.hasMoreSessions(in: ws) == false)

        store.applyRefreshedSessionHead(
            workspaceJid: ws,
            head: Array(all60.prefix(50)),
            state: SessionPageState(total: 60, hasMore: true)
        )
        #expect(store.sessionsByWorkspace[ws]?.count == 60)
        #expect(store.hasMoreSessions(in: ws) == false)
        #expect(store.unloadedSessionCount(in: ws) == 0)

        // 2. User paged to 70 out of 100 sessions; head refresh fetches first 50 with total=100, hasMore=true.
        //    Merged list has 70 < 100 -> paging state stays hasMore=true with total >= 100.
        let first70 = makeSessions(count: 70)
        store.applySessionWindow(
            workspaceJid: ws,
            sessions: first70,
            state: SessionPageState(total: 100, hasMore: true)
        )
        store.applyRefreshedSessionHead(
            workspaceJid: ws,
            head: Array(first70.prefix(50)),
            state: SessionPageState(total: 100, hasMore: true)
        )
        #expect(store.sessionsByWorkspace[ws]?.count == 70)
        #expect(store.hasMoreSessions(in: ws) == true)
        #expect(store.sessionPageStateByWorkspace[ws]?.total == 100)
    }

    @Test("Cancelling refreshImGroups and syncImGroups never leaves loading flags stuck true")
    func imGroupCancellationClearsLoadingFlags() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let refreshGate = StateAsyncGate()
        let syncGate = StateAsyncGate()
        defer {
            Task {
                await refreshGate.release()
                await syncGate.release()
            }
            StateReliabilityURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        StateReliabilityURLProtocol.handler = { req in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/im-groups/sync") {
                await syncGate.arriveAndWait()
                return (200, #"{"success":true,"discovered":1,"updated":0}"#)
            }
            if path.hasSuffix("/im-groups") {
                await refreshGate.arriveAndWait()
                return (200, #"{"imGroups":[]}"#)
            }
            return (200, "{}")
        }

        let store = AppStore(
            keychain: StateReliabilityCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            session: makeMockSession()
        )
        store.connectionState = .connected(demo: false)
        store.workspaces = [WorkspaceGroup(jid: "web:home", name: "Home", folder: "main", isHome: true)]
        store.selectedWorkspaceJid = "web:home"

        // 1. Cancel refreshImGroups mid-flight -> isLoadingImGroups MUST reset to false.
        let refreshTask = Task { await store.refreshImGroups(workspaceJid: "web:home") }
        await refreshGate.waitForArrivals(1)
        #expect(store.isLoadingImGroups == true)
        refreshTask.cancel()
        await refreshGate.release()
        await refreshTask.value
        #expect(store.isLoadingImGroups == false)

        // 2. Cancel syncImGroups mid-flight -> isSyncingImGroups MUST reset to false.
        let syncTask = Task { _ = try? await store.syncImGroups(workspaceJid: "web:home") }
        await syncGate.waitForArrivals(1)
        #expect(store.isSyncingImGroups == true)
        syncTask.cancel()
        await syncGate.release()
        await syncTask.value
        #expect(store.isSyncingImGroups == false)
    }

    @Test("mergeMessageLists and reconcileLatestMessagesPage remove remotely deleted tail messages while preserving in-flight live arrivals")
    func authoritativeReconcileRemovesRemotelyDeletedTailMessage() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            keychain: StateReliabilityCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
        let key = "web:home#agent:s1"

        func msg(_ id: String, _ ts: String) -> ChatMessage {
            ChatMessage(id: id, chatJid: key, sender: "u", senderName: "Alice", content: id, timestamp: ts, isFromMe: false)
        }

        let m1 = msg("m1", "2026-12-07T00:01:00Z")
        let m2 = msg("m2", "2026-12-07T00:02:00Z")
        let m3 = msg("m3", "2026-12-07T00:03:00Z")
        let m4 = msg("m4", "2026-12-07T00:04:00Z")

        // 1. Direct mergeMessageLists with hasAuthoritativeLiveGen: true removes deleted tail m3.
        let directMerged = store.mergeMessageLists(
            fresh: [m1, m2],
            existing: [m1, m2, m3],
            hasMore: false,
            sessionKey: key,
            inFlightLiveIds: [],
            hasAuthoritativeLiveGen: true
        )
        #expect(directMerged.map(\.id) == ["m1", "m2"])

        // 2. Message m3 arrives via WS, gets confirmed by REST [m1, m2, m3] (pruning recentWsIds),
        //    then is remotely deleted on server -> next authoritative reconcile removes m3.
        store.messagesBySessionKey[key] = [m1, m2]
        store.handleSocketEvent(.newMessage(chatJid: key, message: m3))
        let confirmGen = store.currentLiveMessageGen(for: key)
        let confirmed = store.reconcileLatestMessagesPage(
            fresh: [m1, m2, m3],
            hasMore: false,
            for: key,
            startedAtLiveGen: confirmGen
        )
        #expect(confirmed.map(\.id) == ["m1", "m2", "m3"])

        let deleteFetchGen = store.currentLiveMessageGen(for: key)
        // Meanwhile a brand-new live WS message m4 arrives AFTER deleteFetchGen started.
        store.handleSocketEvent(.newMessage(chatJid: key, message: m4))
        let afterDelete = store.reconcileLatestMessagesPage(
            fresh: [m1, m2],
            hasMore: false,
            for: key,
            startedAtLiveGen: deleteFetchGen
        )
        // Deleted tail m3 is removed, while in-flight live m4 survives.
        #expect(afterDelete.map(\.id) == ["m1", "m2", "m4"])
    }

    @Test("toggleMcpServer extracts source from sourceKey and forwards ?source= query parameter")
    func toggleMcpServerForwardsDerivedSource() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let lock = NSLock()
        nonisolated(unsafe) var capturedQueryItems: [URLQueryItem] = []
        defer {
            StateReliabilityURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        StateReliabilityURLProtocol.handler = { req in
            if let url = req.url,
               let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems {
                lock.withLock { capturedQueryItems = items }
            }
            return (200, #"{"success":true}"#)
        }

        let store = AppStore(
            keychain: StateReliabilityCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            session: makeMockSession()
        )
        store.connectionState = .connected(demo: false)

        let server = McpServerItem(id: "filesystem", name: "Filesystem", enabled: true, sourceKey: "system:filesystem")
        store.mcpServers = [server]
        await store.toggleMcpServer(server)

        #expect(lock.withLock { capturedQueryItems } == [URLQueryItem(name: "source", value: "system")])
        #expect(store.mcpServers.first?.enabled == false)
    }

    @Test("restoreOutboxAttachmentsForSelection discards late disk read after pending item was discarded")
    func restoreOutboxAttachmentsDiscardsLateResultAfterDiscard() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let gate = StateAsyncGate()
        defer {
            Task { await gate.release() }
            defaults.removePersistentDomain(forName: suite)
        }

        // Discarding persists the outbox first and rolls back when that fails, so the store
        // needs a signed-in identity with a writable outbox directory.
        let outbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: outbox) }
        let store = AppStore(
            keychain: StateReliabilityCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            outboxDirectory: outbox,
            autoRestore: false,
            enableWebSocket: false
        )
        store.activateIdentity(serverURL: "https://claw.example.com", username: "alice")
        let key = "web:home#agent:s1"
        let photo = OutgoingImageAttachment(id: "img-1", data: "QUFB", mimeType: "image/png", fileName: "shot.png")
        let ref = OutboxAttachmentRef(id: photo.id, type: photo.type, mimeType: photo.mimeType, fileName: photo.fileName, fileKey: "k-0")

        store.draftsBySessionKey[store.draftKey(key)] = SyncedDraft(text: "retry me")
        store.pendingOutgoing["pending-1"] = PendingOutgoingMessage(
            id: "pending-1",
            sessionKey: key,
            content: "retry me",
            attachments: [],
            persistedAttachmentRefs: [ref],
            mode: .queue,
            timestamp: "2026-12-07T02:00:00Z",
            isSending: false,
            draftText: "retry me"
        )
        store.loadOutboxAttachmentsForSelection = { _, _ in
            await gate.arriveAndWait()
            return [photo]
        }

        store.applySessionSelection(workspaceJid: "web:home", sessionId: "s1", switchToChat: false)
        let restoreTask = Task {
            await store.restoreOutboxAttachmentsForSelection(key: key, generation: store.loginGeneration)
        }
        await gate.waitForArrivals(1)

        // Pending entry is discarded while disk read is in flight.
        store.discardPendingMessage("pending-1")
        await gate.release()
        await restoreTask.value

        #expect(store.pendingOutgoing["pending-1"] == nil)
        #expect(store.attachmentsBySessionKey[key] == nil)
        #expect(store.composerAttachments.isEmpty)
    }

    @Test("refreshInboxQuestions discards stale message pages after an authoritative history clear")
    func refreshInboxQuestionsDiscardsStalePageAfterClear() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        let gate = StateAsyncGate()
        defer {
            Task { await gate.release() }
            StateReliabilityURLProtocol.handler = nil
            defaults.removePersistentDomain(forName: suite)
        }

        let key = "web:home#agent:s1"
        StateReliabilityURLProtocol.handler = { req in
            if req.url?.path.hasSuffix("/messages") == true {
                await gate.arriveAndWait()
                return (200, #"{"messages":[{"id":"stale-m1","chat_jid":"web:home#agent:s1","sender":"u","sender_name":"Alice","content":"旧消息","timestamp":"2026-12-07T00:01:00Z","is_from_me":false}],"hasMore":true}"#)
            }
            return (200, "{}")
        }

        let store = AppStore(
            keychain: StateReliabilityCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: makeMockSession(),
            autoRestore: false,
            enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(
            baseURL: URL(string: "https://claw.example.com")!,
            sessionToken: "tok.sig",
            session: makeMockSession()
        )
        store.connectionState = .connected(demo: false)
        store.workspaces = [WorkspaceGroup(jid: "web:home", name: "Home", folder: "main", isHome: true)]
        store.sessionsByWorkspace = ["web:home": [SessionInfo(id: "s1", name: "主对话", createdAt: "2026-12-07T00:00:00Z")]]

        let inboxTask = Task { await store.refreshInboxQuestions() }
        await gate.waitForArrivals(1)

        // Authoritative clear happens while inbox sweep is awaiting /messages.
        store.markAuthoritativeMessageReconcile(for: key)
        store.messagesBySessionKey[key] = []
        store.hasMoreMessagesBySessionKey[key] = false

        await gate.release()
        await inboxTask.value

        #expect(store.messagesBySessionKey[key]?.isEmpty == true)
        #expect(store.hasMoreMessagesBySessionKey[key] == false)
    }
}
