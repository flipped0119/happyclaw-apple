import Foundation
import HappyClawChatUI
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawFeatureSupport
import HappyClawKit
import Testing

@MainActor
private final class Wave2BadgeAuthorization: PendingBadgeAuthorizing {
    var result: Result<Bool, URLError> = .success(false)
    var requests = 0

    func requestBadgePermission() async throws -> Bool {
        requests += 1
        return try result.get()
    }

    func setCount(_ count: Int) async throws {}
}

@Suite("Wave 2 paging, review and platform domains")
@MainActor
struct Wave2PagingReviewDomainsTests {
    private let jid = "web:w"
    private let transport = StubHTTPTransport()

    private func withStore(_ body: @MainActor (AppStore) async throws -> Void) async throws {
        let suite = "io.happyclaw.tests.wave2.\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let store = AppStore(
            keychain: InMemoryCredentialStore(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
            autoRestore: false, enableWebSocket: false, persistsSessionState: false
        )
        let url = try #require(URL(string: "https://claw.example.com"))
        store.serverURLString = url.absoluteString
        store.apiClient = store.makeAPIClient(baseURL: url, sessionToken: "test")
        store.selectedWorkspaceJid = jid
        store.selectedSessionId = "s0"
        try await body(store)
    }

    private func sessions(_ count: Int) -> [SessionInfo] {
        (0..<count).map { index in
            let time = String(format: "2026-01-01T00:%02d:%02dZ", (count - index) / 60, (count - index) % 60)
            return SessionInfo(id: "s\(index)", name: "Session \(index)", createdAt: time, lastActiveAt: time)
        }
    }

    @Test func refreshedHeadKeepsOnlyServerPagedTail() async throws {
        try await withStore { store in
            let rows = sessions(4)
            let head = [rows[0], rows[2]]
            let state = SessionPageState(total: 6, hasMore: true)
            store.sessionsByWorkspace["cache"] = rows
            store.applySessionWindow(workspaceJid: jid, sessions: rows, state: state)
            SessionPagingCoordinator.applyRefreshedSessionHead(store: store, workspaceJid: jid, head: head, state: state)
            store.applyRefreshedSessionHead(workspaceJid: "cache", head: head, state: state)
            #expect(store.sessionsByWorkspace[jid]?.map(\.id) == ["s0", "s2", "s3"])
            #expect(store.sessionsByWorkspace["cache"]?.map(\.id) == ["s0", "s2"])
            #expect(store.sessionPaging.refreshEpoch[jid] == 1)
            #expect(store.sessionPaging.pagedThisRun.contains(jid))
            #expect(store.unloadedSessionCount(in: jid) == 3)
        }
    }

    private struct Page: Encodable {
        let agents: [SessionInfo]
        let total: Int
        let hasMore: Bool
    }

    @Test func pagingOverlapFrontierAndDeepLink() async throws {
        let rows = sessions(101)
        let requests = LockedBox<[String]>([])
        transport.handler = { request in
            guard let url = request.url, url.path.hasSuffix("/agents"),
                  let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                  let offset = query.first(where: { $0.name == "offset" })?.value.flatMap(Int.init),
                  let limit = query.first(where: { $0.name == "limit" })?.value.flatMap(Int.init)
            else { throw URLError(.badURL) }
            requests.withLock { $0.append("\(offset)/\(limit)") }
            let page = Page(agents: Array(rows.dropFirst(offset).prefix(limit)), total: rows.count,
                            hasMore: offset + limit < rows.count)
            return StubHTTPTransport.response(for: request, data: try JSONEncoder().encode(page))
        }
        try await withStore { store in
            let client = try #require(store.apiClient)
            let first = try await AppStore.fetchSessionWindow(client: client, workspaceJid: jid)
            SessionPagingCoordinator.applySessionWindow(store: store, workspaceJid: jid, sessions: first.sessions, state: first.state)
            #expect(store.unloadedSessionCount(in: jid) == 51)
            let result = await SessionPagingCoordinator.loadMoreSessions(store: store, workspaceJid: jid)
            #expect(result == .loaded)
            #expect(store.sharedData.sessionPageLoads.isEmpty)
            #expect(store.sessionPaging.browsedCount[jid] == 98)
            #expect(store.sessionRefreshTarget(in: jid) == 98)
            #expect(store.unloadedSessionCount(in: jid) == 3)
            #expect(store.sessionTotal(in: jid) == 101)
            let cut = store.feedFrontierCut(rows, session: { $0 }, workspaceJids: [jid])
            #expect(cut.visible.map(\.id) == rows.prefix(98).map(\.id))
            #expect(cut.frontierWorkspaceJid == jid)
            #expect(cut.frontier?.id == "s97")
            let found = await SessionPagingCoordinator.ensureSessionLoaded(store: store, workspaceJid: jid, sessionId: "s100")
            #expect(found)
            #expect(store.sessionsByWorkspace[jid]?.map(\.id) == rows.map(\.id))
            #expect(store.sessionPaging.browsedCount[jid] == 98)
            #expect(!store.hasMoreSessions(in: jid))
            #expect(store.unloadedSessionCount(in: jid) == 0)
            #expect(store.sessionTotal(in: jid) == 101)
            #expect(requests.value == ["0/50", "48/50", "96/200"])
        }
    }

    @Test func pagingFailuresRespectCallerPolicy() async throws {
        transport.statusBodyHandler = { _ in (500, #"{"error":"boom"}"#) }
        try await withStore { store in
            store.applySessionWindow(workspaceJid: jid, sessions: sessions(3), state: SessionPageState(total: 5, hasMore: true))
            let quiet = await SessionPagingCoordinator.loadMoreSessions(store: store, workspaceJid: jid, reportsFailure: false)
            guard case .failed(let message) = quiet else {
                Issue.record("Expected a failed page")
                return
            }
            #expect(message.hasPrefix("加载更多会话失败："))
            #expect(store.chatError == nil)
            let reported = await store.loadMoreSessions(workspaceJid: jid, reportsFailure: true)
            #expect(reported == .failed(message))
            #expect(store.chatError == message)
            #expect(store.sharedData.sessionPageLoads.isEmpty)
            #expect(store.unloadedSessionCount(in: jid) == 2)
        }
    }

    @Test func reviewErrorsStayWithTheirFiles() async throws {
        try await withStore { store in
            let missing = try #require(store.reviewTarget(path: "missing.md"))
            let file = try #require(WorkspaceReviewCoordinator.reviewTarget(store: store, path: "notes.md"))
            transport.statusBodyHandler = { _ in (404, #"{"error":"missing"}"#) }
            let text = await WorkspaceReviewCoordinator.readReviewText(store: store, missing)
            #expect(text == nil)
            let missingError = try #require(store.domainErrors[missing.id])
            #expect(missingError.contains("移动或删除"))
            let methods = LockedBox<[String]>([])
            transport.statusBodyHandler = { request in
                methods.withLock { $0.append(request.httpMethod ?? "") }
                if request.httpMethod == "GET" { return (200, #"{"content":"old","size":3}"#) }
                return (403, #"{"error":"只读工作区"}"#)
            }
            let saved = await WorkspaceReviewCoordinator.saveReviewText(store: store, file, original: "old", draft: "new")
            #expect(!saved)
            #expect(methods.value == ["GET", "PUT"])
            #expect(store.domainErrors[file.id] == "只读工作区")
            #expect(store.workflowBusyKeys.isEmpty)
            #expect(await store.readReviewText(file) == "old")
            #expect(store.domainErrors[file.id] == nil)
            #expect(store.domainErrors[missing.id] == missingError)
            #expect(store.chatError == nil)
        }
    }

    @Test func conflictAndDirectoryValidation() async throws {
        let calls = LockedBox<[String]>([])
        transport.statusBodyHandler = { request in
            calls.withLock { $0.append(request.httpMethod ?? "") }
            if request.httpMethod == "GET" { return (200, #"{"content":"current","size":7}"#) }
            return (409, #"{"error":"conflict"}"#)
        }
        try await withStore { store in
            let file = try #require(store.reviewTarget(path: "notes.md"))
            #expect(!(await store.saveReviewText(file, original: "stale", draft: "draft")))
            #expect(calls.value == ["GET"])
            #expect(store.domainErrors[file.id]?.contains("草稿已保留") == true)
            #expect(!(await store.saveReviewText(file, original: "current", draft: "draft")))
            #expect(store.domainErrors[file.id] == "文件已被其他会话修改。草稿已保留，请重新加载后合并。")
            let valid = await WorkspaceReviewCoordinator.createReviewDirectory(store: store, file, name: "../bad")
            #expect(!valid)
            #expect(store.domainErrors[file.id]?.contains("有效目录名") == true)
            #expect(calls.value == ["GET", "GET", "PUT"])
            #expect(store.workflowBusyKeys.isEmpty)
        }
    }

    @Test func browserURLIncludesCheckout() async throws {
        try await withStore { store in
            store.workspaces = [WorkspaceGroup(jid: jid, name: "Docs", folder: "docs")]
            #expect(store.reviewBrowserURL?.absoluteString == "https://claw.example.com/chat/docs?agent=s0")
            store.serverURLString = "file:///invalid"
            #expect(WorkspaceReviewCoordinator.reviewBrowserURL(store: store) == nil)
        }
    }

    @Test func badgePermissionAndPersistence() async throws {
        try await withStore { store in
            let auth = Wave2BadgeAuthorization()
            store.badgeAuthorization = auth
            let key = "happyclaw.pending_badge_enabled.v1"
            await store.setPendingBadgeEnabled(true)
            #expect(!store.pendingBadgeEnabled)
            #expect(store.domainErrors["badge"]?.contains("系统设置") == true)
            auth.result = .success(true)
            await WorkspaceReviewCoordinator.setPendingBadgeEnabled(store: store, true)
            #expect(store.pendingBadgeEnabled)
            #expect(store.userDefaults.bool(forKey: key))
            #expect(store.domainErrors["badge"] == nil)
            await store.setPendingBadgeEnabled(false)
            #expect(!store.pendingBadgeEnabled)
            #expect(!store.userDefaults.bool(forKey: key))
            #expect(auth.requests == 2)
            auth.result = .failure(URLError(.notConnectedToInternet))
            await store.setPendingBadgeEnabled(true)
            #expect(store.domainErrors["badge"]?.hasPrefix("请求角标权限失败：") == true)
            #expect(!store.pendingBadgeEnabled)
            #expect(!store.requestingBadgePermission)
            await store.badgeUpdateTask?.value
        }
    }

    @Test(arguments: [404, 405])
    func unsupportedRoutesObserveTTL(status: Int) async throws {
        let counts = LockedBox<[String: Int]>([:])
        transport.statusBodyHandler = { request in
            let path = request.url?.path ?? ""
            counts.withLock { $0[path, default: 0] += 1 }
            if path == "/api/automations" { return (200, #"{"automations":[]}"#) }
            return (status, #"{"error":"unsupported"}"#)
        }
        try await withStore { store in
            await PlatformDomainsCoordinator.loadPlatformOverviewIfNeeded(store: store)
            await PlatformDomainsCoordinator.loadChatSkillsIfNeeded(store: store)
            await store.loadAutomationsAndWorkItemsIfNeeded()
            await store.loadChatSkillsIfNeeded()
            #expect(counts.value["/api/work-items"] == 1)
            #expect(counts.value["/api/skills"] == 1)
            #expect(store.domainErrors.isEmpty)
            #expect(store.loadedPlatformCounts.isEmpty)
            #expect(store.skills.isEmpty)
        }
    }

    @Test func overviewFailureCanRetryImmediately() async throws {
        transport.statusBodyHandler = { request in
            if request.url?.path == "/api/automations" { return (200, #"{"automations":[]}"#) }
            return (500, #"{"error":"boom"}"#)
        }
        try await withStore { store in
            await PlatformDomainsCoordinator.refreshPlatformOverview(store: store)
            #expect(!store.isRefreshingDomain)
            #expect(store.domainErrors[PlatformDomainKey.workItems]?.hasPrefix("加载工作项失败：") == true)
            #expect(store.platformToast == "部分平台数据加载失败：工作项")
            transport.statusBodyHandler = { _ in (200, #"{"items":[]}"#) }
            await store.loadPlatformOverviewIfNeeded()
            #expect(store.loadedPlatformCounts == [.workItems])
            #expect(store.domainErrors.isEmpty)
        }
    }

    @Test func workspaceListingUploadAndHostOpen() async throws {
        transport.statusBodyHandler = { request in
            if request.url?.path.hasSuffix("/open-directory") == true { return (200, #"{"success":true}"#) }
            if request.httpMethod == "POST" { return (200, #"{"files":["new.txt"]}"#) }
            return (200, #"{"files":[{"name":"a.md","path":"docs/a.md","type":"file"}]}"#)
        }
        try await withStore { store in
            let list = await PlatformDomainsCoordinator.fetchWorkspaceFilesList(
                store: store, workspaceJid: jid, sessionId: "s0", subpath: "docs")
            let files = try list.get()
            #expect(files.map(\.path) == ["docs/a.md"])
            #expect(store.filesByWorkspace[jid] == nil)
            let upload = await store.uploadWorkspaceFileToDirectory(
                workspaceJid: jid, sessionId: "s0", subpath: "docs", filename: "new.txt",
                mimeType: "text/plain", data: Data("abc".utf8))
            let uploaded = try upload.get()
            #expect(uploaded == [UploadedFileResult(name: "new.txt", path: "docs/new.txt", size: 3)])
            #expect(store.platformToast == "已上传 new.txt")
            await store.openWorkspaceDirectoryOnHost(workspaceJid: jid, sessionId: "s0", subpath: "docs")
            #expect(store.platformToast == "已在宿主机访达中打开目录")
            #expect(store.chatError == nil)
        }
    }

    @Test func workspaceErrorsUseSeparateChannels() async throws {
        transport.statusBodyHandler = { _ in (403, #"{"error":"无权限"}"#) }
        try await withStore { store in
            let list = await store.fetchWorkspaceFilesList(workspaceJid: jid, sessionId: nil)
            let upload = await PlatformDomainsCoordinator.uploadWorkspaceFileToDirectory(
                store: store, workspaceJid: jid, sessionId: nil, subpath: "", filename: "new.txt",
                mimeType: "text/plain", data: Data("abc".utf8))
            guard case .failure(let listError) = list, case .failure(let uploadError) = upload else {
                Issue.record("Expected listing and upload failures")
                return
            }
            #expect((listError as? HappyClawAPIError)?.statusCode == 403)
            #expect((uploadError as? HappyClawAPIError)?.statusCode == 403)
            #expect(store.chatError == nil)
            await PlatformDomainsCoordinator.openWorkspaceDirectoryOnHost(store: store, workspaceJid: jid, sessionId: nil)
            #expect(store.chatError == listError.localizedDescription)
            #expect(store.platformToast == nil)
        }
    }
}
