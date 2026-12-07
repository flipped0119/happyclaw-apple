import Foundation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

private final class ReviewCredentials: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}
private final class ReviewStoreProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) async -> (Int, String))?
    private var loadingTask: Task<Void, Never>?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        loadingTask = Task { @Sendable [self, request = request] in
            let (status, text) = await ReviewStoreProtocol.handler?(request) ?? (500, "{}")
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(text.utf8)); client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() { loadingTask?.cancel() }
}
private final class ReviewRequestLog: @unchecked Sendable {
    let lock = NSLock()
    private var values: [URLRequest] = []
    func append(_ request: URLRequest) { lock.withLock { values.append(request) } }
    var requests: [URLRequest] { lock.withLock { values } }
}
@MainActor
private final class FakeBadgeAuthorization: PendingBadgeAuthorizing {
    var granted = false
    var requests = 0
    var counts: [Int] = []
    var wait: AsyncStream<Void>?
    func requestBadgePermission() async throws -> Bool {
        requests += 1
        if let wait { for await _ in wait { break } }
        return granted
    }
    func setCount(_ count: Int) async throws { counts.append(count) }
}
@Suite("Batch 3 review Store", .serialized)
@MainActor
struct ReviewTests {
    func makeStore() -> AppStore {
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [ReviewStoreProtocol.self]
        let defaults = UserDefaults(suiteName: "b3-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let store = AppStore(keychain: ReviewCredentials(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: URLSession(configuration: config), stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("b3-\(UUID())"), autoRestore: false, enableWebSocket: false)
        store.activateIdentity(serverURL: "https://a.example", username: "alice")
        store.currentUser = UserPublic(id: "alice", username: "alice")
        store.apiClient = HappyClawAPIClient(baseURL: URL(string: "https://a.example")!, sessionToken: "a", session: store.urlSession)
        store.connectionState = .connected(demo: false)
        store.selectedWorkspaceJid = "web:w"; store.selectedSessionId = "s"
        return store
    }
    @Test func conflictDoesNotPUTAndReportsRecoverableDraft() async throws {
        let store = makeStore()
        let file = try #require(store.reviewTarget(path: "readme.md"))
        let requests = ReviewRequestLog()
        ReviewStoreProtocol.handler = { req in
            requests.append(req)
            return (200, #"{"content":"其他人修改","size":15}"#)
        }
        defer { ReviewStoreProtocol.handler = nil }
        #expect(!(await store.saveReviewText(file, original: "原文", draft: "我的草稿")))
        #expect(requests.requests.map(\.httpMethod) == ["GET"])
        #expect(store.domainErrors[file.id]?.contains("草稿已保留") == true)
        #expect(store.workflowBusyKeys.isEmpty)
    }
    @Test func saveWritesDraftOnlyAfterFreshComparisonAndHandlesPUTError() async throws {
        let store = makeStore()
        let target = try #require(store.reviewTarget(path: "a.md"))
        let requests = ReviewRequestLog()
        ReviewStoreProtocol.handler = { req in
            requests.append(req)
            if req.httpMethod == "GET" { return (200, #"{"content":"原文","size":6}"#) }
            return (403, #"{"error":"只读工作区"}"#)
        }
        defer { ReviewStoreProtocol.handler = nil }
        #expect(!(await store.saveReviewText(target, original: "原文", draft: "修改")))
        #expect(requests.requests.map(\.httpMethod) == ["GET", "PUT"])
        #expect(store.domainErrors[target.id] == "只读工作区")
        ReviewStoreProtocol.handler = { req in req.httpMethod == "GET" ? (200, #"{"content":"原文","size":6}"#) : (200, #"{"success":true}"#) }
        #expect(await store.saveReviewText(target, original: "原文", draft: "修改"))
        #expect(store.domainErrors[target.id] == nil)
    }
    @Test("Retired identity cannot receive review responses or issue subsequent PUT", arguments: ["read", "save", "download", "delete", "mkdir", "status", "diff"])
    func retiredIdentity(action: String) async throws {
        let store = makeStore(), start = AsyncStream.makeStream(of: Void.self), release = AsyncStream.makeStream(of: Void.self)
        let target = try #require(store.reviewTarget(path: "a.md"))
        let requests = ReviewRequestLog()
        ReviewStoreProtocol.handler = { req in
            requests.append(req)
            start.continuation.yield(())
            for await _ in release.stream { break }
            return (200, #"{"content":"旧内容","size":9,"state":"ok","files":[],"diff":"old","success":true}"#)
        }
        defer { ReviewStoreProtocol.handler = nil }
        let pending = Task {
            switch action {
            case "read": #expect(await store.readReviewText(target) == nil)
            case "save": #expect(!(await store.saveReviewText(target, original: "旧内容", draft: "新内容")))
            case "download": #expect(await store.downloadReviewFile(target) == nil)
            case "delete": #expect(!(await store.deleteReviewFile(target)))
            case "mkdir": #expect(!(await store.createReviewDirectory(target, name: "new")))
            case "status": #expect(await store.readGitStatus(target, scope: "working") == nil)
            default: #expect(await store.readGitDiff(target, file: GitReviewFile(path: "a"), scope: "working") == nil)
            }
        }
        for await _ in start.stream { break }
        store.enterDemoMode()
        let demo = store.currentOwner
        release.continuation.yield(())
        await pending.value
        #expect(!requests.requests.isEmpty)
        #expect(requests.requests.allSatisfy { $0.httpMethod != "PUT" })
        #expect(demo.domainErrors.isEmpty)
        #expect(demo.workflowBusyKeys.isEmpty)
    }
    @Test func directoryErrorsAreVisibleAndWritesKeepCheckoutScope() async throws {
        let store = makeStore()
        let directory = try #require(store.reviewTarget(path: "docs"))
        #expect(!(await store.createReviewDirectory(directory, name: "../bad")))
        #expect(store.domainErrors[directory.id] != nil)
        store.selectedWorkspaceJid = "web:other"; store.selectedSessionId = "other"
        let requests = ReviewRequestLog()
        ReviewStoreProtocol.handler = { req in
            requests.append(req)
            return (403, #"{"error":"目录只读"}"#)
        }
        defer { ReviewStoreProtocol.handler = nil }
        #expect(!(await store.createReviewDirectory(directory, name: "new")))
        // 只看建目录请求：其他测试遗留的异步请求可能先落到共享的 handler 上。
        let request = try #require(requests.requests.first { $0.httpMethod == "POST" && $0.url!.path.hasSuffix("/directories") })
        #expect(request.url!.path.contains("/web:w/"))
        #expect(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems?.first?.value == "s")
        #expect(store.domainErrors[directory.id] == "目录只读")
    }
    @Test func demoReadsAndSharingWorkAndMutationsExplainDisabledState() async throws {
        let store = makeStore().enteringDemoMode()
        let target = try #require(store.reviewTarget(path: "ARCHITECTURE.md"))
        #expect(await store.readReviewText(target)?.contains("工作区阅读演示") == true)
        let url = try #require(await store.downloadReviewFile(target))
        #expect(try String(contentsOf: url, encoding: .utf8).contains("工作区阅读演示"))
        try FileManager.default.removeItem(at: url.deletingLastPathComponent())
        #expect(await store.readGitStatus(target, scope: "working")?.files?.count == 1)
        #expect(!(await store.saveReviewText(target, original: "", draft: "")))
        #expect(store.domainErrors[target.id]?.contains("只读") == true)
    }
    @Test func badgeOptInDenialDisableAndPersistence() async {
        let store = makeStore(), authorization = FakeBadgeAuthorization()
        store.badgeAuthorization = authorization
        #expect(!store.pendingBadgeEnabled)
        await store.setPendingBadgeEnabled(true)
        #expect(!store.pendingBadgeEnabled && authorization.requests == 1)
        #expect(store.domainErrors["badge"]?.contains("系统设置") == true)
        authorization.granted = true
        await store.setPendingBadgeEnabled(true)
        #expect(store.pendingBadgeEnabled && store.userDefaults.bool(forKey: "happyclaw.pending_badge_enabled.v1"))
        await store.setPendingBadgeEnabled(false)
        #expect(!store.pendingBadgeEnabled)
        #expect(!store.userDefaults.bool(forKey: "happyclaw.pending_badge_enabled.v1"))
        #if os(iOS)
        await store.badgeUpdateTask?.value
        #expect(authorization.counts.last == 0)
        #endif
    }
    @Test func permissionResponseCannotEnableBadgeAfterIdentityRetires() async {
        let store = makeStore(), authorization = FakeBadgeAuthorization()
        let release = AsyncStream.makeStream(of: Void.self)
        authorization.granted = true; authorization.wait = release.stream
        store.badgeAuthorization = authorization
        let pending = Task { await store.setPendingBadgeEnabled(true) }
        while authorization.requests == 0 { await Task.yield() }
        store.enterDemoMode()
        let demo = store.currentOwner
        release.continuation.yield(())
        await pending.value
        #expect(!demo.pendingBadgeEnabled)
        #expect(demo.domainErrors.isEmpty)
        #expect(!demo.requestingBadgePermission)
    }
    @Test func failedBrowseCannotExposePriorCheckoutFiles() async {
        let store = makeStore()
        store.filesByWorkspace["web:w"] = [WorkspaceFileEntry(name: "old.md", path: "old.md", type: "file")]
        ReviewStoreProtocol.handler = { _ in (403, #"{"error":"无权限"}"#) }
        defer { ReviewStoreProtocol.handler = nil }
        await store.browseWorkspaceFiles(subpath: "docs")
        #expect(store.activeFiles.isEmpty)
        #expect(store.chatError?.contains("无权限") == true)
    }
    @Test func disablingWhilePermissionRequestIsPendingWins() async {
        let store = makeStore(), authorization = FakeBadgeAuthorization()
        let release = AsyncStream.makeStream(of: Void.self)
        authorization.granted = true; authorization.wait = release.stream
        store.badgeAuthorization = authorization
        let pending = Task { await store.setPendingBadgeEnabled(true) }
        while authorization.requests == 0 { await Task.yield() }
        await store.setPendingBadgeEnabled(false)
        release.continuation.yield(())
        await pending.value
        #expect(!store.pendingBadgeEnabled)
        #expect(!store.requestingBadgePermission)
    }
    @Test func workspaceRootReviewTargetOmitsAgentIdAndMatchesSessionWhenSet() async throws {
        let store = makeStore()
        store.sessionsByWorkspace["web:w"] = [
            SessionInfo(id: "worktree-first", name: "WT", status: "idle", createdAt: "")
        ]
        let requests = ReviewRequestLog()
        ReviewStoreProtocol.handler = { req in
            requests.append(req)
            if req.url?.path.hasSuffix("/files") == true && req.httpMethod == "GET" {
                return (200, #"{"files":[{"name":"a.md","path":"a.md","type":"file"}]}"#)
            }
            return (200, #"{"success":true}"#)
        }
        defer { ReviewStoreProtocol.handler = nil }

        let rootTarget = WorkspaceReviewTarget(generation: store.loginGeneration, workspaceJid: "web:w", sessionId: nil, path: "a.md")
        let rootDirTarget = WorkspaceReviewTarget(generation: store.loginGeneration, workspaceJid: "web:w", sessionId: nil, path: "")
        _ = await store.fetchWorkspaceFilesList(workspaceJid: "web:w", sessionId: nil, subpath: "")
        #expect(await store.deleteReviewFile(rootTarget))
        #expect(await store.createReviewDirectory(rootDirTarget, name: "sub"))

        #expect(requests.requests.count == 3)
        for req in requests.requests {
            let items = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            #expect(items.contains(where: { $0.name == "agentId" }) == false)
        }

        let wtRequests = ReviewRequestLog()
        ReviewStoreProtocol.handler = { req in
            wtRequests.append(req)
            if req.url?.path.hasSuffix("/files") == true && req.httpMethod == "GET" {
                return (200, #"{"files":[{"name":"b.md","path":"b.md","type":"file"}]}"#)
            }
            return (200, #"{"success":true}"#)
        }
        let wtTarget = WorkspaceReviewTarget(generation: store.loginGeneration, workspaceJid: "web:w", sessionId: "worktree-first", path: "b.md")
        _ = await store.fetchWorkspaceFilesList(workspaceJid: "web:w", sessionId: "worktree-first", subpath: "")
        #expect(await store.deleteReviewFile(wtTarget))

        #expect(wtRequests.requests.count == 2)
        for req in wtRequests.requests {
            let items = URLComponents(url: req.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let agentIds = items.filter { $0.name == "agentId" }.map(\.value)
            #expect(agentIds == ["worktree-first"])
        }
    }
}
