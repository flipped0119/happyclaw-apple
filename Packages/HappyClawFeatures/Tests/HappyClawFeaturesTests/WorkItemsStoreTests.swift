import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures
import HappyClawFeatureSupport

private struct WorkItemsFixtureCredentials: CredentialStoring {
    func load() -> ServerCredentials? { nil }
    func save(_ credentials: ServerCredentials) throws {}
    func clear() {}
}

@Suite("账号工作项队列", .timeLimit(.minutes(1)))
@MainActor
struct WorkItemsStoreTests {
    private func makeEnvironment(defaults: UserDefaults, transport: StubHTTPTransport, directory: URL) -> AppEnvironment {
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        return AppEnvironment(
            keychain: WorkItemsFixtureCredentials(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport, stateCacheDirectory: directory, autoRestore: false, enableWebSocket: false,
            registerAsActive: false, wireSystemServices: false
        )
    }

    @Test("同账号的两个窗口共用工作区快照和在途请求")
    func workspaceWorkItemReadsCoalesceAcrossScenes() async throws {
        let suite = "hc-work-items-coalesce-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let started = AsyncStream.makeStream(of: Void.self)
        let joined = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            joined.continuation.finish()
            release.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let requests = LockedBox(0)
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            requests.withLock { $0 += 1 }
            #expect(request.url?.query?.contains("limit=50") == true)
            started.continuation.yield(())
            for await _ in release.stream { break }
            return (200, #"{"items":[{"id":"item","title":"后台任务","status":"open","workspace_jid":"web:queue"}]}"#)
        }
        let env = makeEnvironment(defaults: defaults, transport: transport, directory: directory)
        let url = try #require(URL(string: "https://claw.example"))
        let (_, account) = env.replaceSession(serverURL: url.absoluteString, username: "fixture")
        account.store.apiClient = account.store.makeAPIClient(baseURL: url, sessionToken: "fixture", enableResponseCache: false)
        account.store.workspaces = [WorkspaceGroup(jid: "web:queue", name: "队列", folder: "queue", workMode: "multi")]
        let firstWindow = env.makeSceneSession()
        let secondWindow = env.makeSceneSession()
        #expect(firstWindow.accountSession?.workItemsStore === secondWindow.accountSession?.workItemsStore)
        let first = Task { await firstWindow.accountSession?.loadWorkspaceWorkItems(workspaceJid: "web:queue") }
        var arrivals = started.stream.makeAsyncIterator()
        try #require(await arrivals.next() != nil)
        let second = Task {
            joined.continuation.yield(())
            await secondWindow.accountSession?.loadWorkspaceWorkItems(workspaceJid: "web:queue")
        }
        var joins = joined.stream.makeAsyncIterator()
        try #require(await joins.next() != nil)
        #expect(account.taskScope.activeTaskCount == 1)
        release.continuation.finish()
        await first.value
        await second.value
        #expect(requests.value == 1)
        #expect(account.workItemsStore.itemsByWorkspace["web:queue"]?.map(\.id) == ["item"])
        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("切换账号时丢弃旧审批结果，即使两个账号有同名工作项")
    func lateWorkItemApprovalStaysWithIssuingAccount() async throws {
        let suite = "hc-work-items-approval-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            #expect(request.httpMethod == "POST")
            started.continuation.yield(())
            for await _ in release.stream { break }
            return (200, #"{"item":{"id":"same","title":"旧账号已批准","status":"open","stage":"working"}}"#)
        }
        let env = makeEnvironment(defaults: defaults, transport: transport, directory: directory)
        let url = try #require(URL(string: "https://claw.example"))
        let (_, previous) = env.replaceSession(serverURL: url.absoluteString, username: "old")
        previous.store.apiClient = previous.store.makeAPIClient(baseURL: url, sessionToken: "fixture")
        let original = WorkItem(id: "same", title: "旧账号", status: "open")
        previous.workItemsStore.applyOverview([original])
        let approving = Task { await previous.actOnWorkItem(original, approve: true) }
        var arrivals = started.stream.makeAsyncIterator()
        try #require(await arrivals.next() != nil)
        #expect(previous.workItemsStore.busyItemIDs == ["same"])
        let (closing, replacement) = env.replaceSession(serverURL: url.absoluteString, username: "new")
        let current = WorkItem(id: "same", title: "新账号", status: "open")
        replacement.workItemsStore.applyOverview([current])
        release.continuation.finish()
        await approving.value
        await closing?.value
        #expect(previous.workItemsStore.items.isEmpty)
        #expect(previous.workItemsStore.busyItemIDs.isEmpty)
        #expect(previous.workItemsStore.detailErrors.isEmpty)
        #expect(replacement.workItemsStore.items == [current])
        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("needs=me 与工作区全量快照隔离：WS 非待处理项不污染收件箱，下拉刷新不抹掉运行中与已结束任务")
    func needsMeIsolationAndPullRefreshPreservesRunningAndEndedTasks() async throws {
        let suite = "hc-work-items-isolation-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
        let transport = StubHTTPTransport()
        let env = makeEnvironment(defaults: defaults, transport: transport, directory: directory)
        let url = try #require(URL(string: "https://claw.example"))
        let (_, account) = env.replaceSession(serverURL: url.absoluteString, username: "fixture")
        let store = account.workItemsStore

        let approval = WorkItem(
            id: "wi-approve", title: "审批发布", status: "open", workspaceName: "主工作区",
            updatedAt: "2026-12-05T10:00:00Z", workspaceJid: "web:w1", agentId: "s1", stage: "approval"
        )
        let running = WorkItem(
            id: "wi-running", title: "后台构建", status: "open", workspaceName: "主工作区",
            updatedAt: "2026-12-05T10:05:00Z", workspaceJid: "web:w1", agentId: "s2", stage: "working"
        )
        let ended = WorkItem(
            id: "wi-ended", title: "历史归档", status: "ended", workspaceName: "主工作区",
            updatedAt: "2026-12-05T09:00:00Z", workspaceJid: "web:w1", agentId: "s3", stage: "ended",
            endedAt: "2026-12-05T09:00:00Z"
        )
        let answer = WorkItem(
            id: "wi-answer", title: "等待回答", status: "open", workspaceName: "主工作区",
            updatedAt: "2026-12-05T10:10:00Z", workspaceJid: "web:w1", agentId: "s4", stage: "answer",
            attention: "请选择发布通道？"
        )

        store.applyOverview([approval])
        #expect(store.needsMeItems.map(\.id) == ["wi-approve"])

        // WS pushes running and ended items: they must enter workspace/allItems but NEVER pollute needsMeItems
        store.merge(running)
        store.merge(ended)
        #expect(store.needsMeItems.map(\.id) == ["wi-approve"])
        #expect(store.waitingAnswerKeys.isEmpty)
        #expect(store.allItems.map(\.id) == ["wi-running", "wi-approve", "wi-ended"])

        // WS pushes answer item: enters needsMeItems & waitingAnswerKeys
        store.merge(answer)
        #expect(store.needsMeItems.map(\.id) == ["wi-answer", "wi-approve"])
        #expect(store.waitingAnswerKeys == ["web:w1#agent:s4"])

        // Pull-to-refresh of needs=me returns only [approval]: must NOT wipe running/ended from itemsByWorkspace/allItems
        store.applyOverview([approval])
        #expect(store.needsMeItems.map(\.id) == ["wi-approve"])
        #expect(store.itemsByWorkspace["web:w1"]?.map(\.id).contains("wi-running") == true)
        #expect(store.itemsByWorkspace["web:w1"]?.map(\.id).contains("wi-ended") == true)
        #expect(store.filteredItems(by: .inProgress).map(\.id) == ["wi-running"])
        #expect(store.filteredItems(by: .ended).map(\.id) == ["wi-ended"])

        // Transitioning approval -> working via WS removes it from needsMeItems while keeping it in inProgress
        let approvedRunning = WorkItem(
            id: "wi-approve", title: "审批发布", status: "open", workspaceName: "主工作区",
            updatedAt: "2026-12-05T10:15:00Z", workspaceJid: "web:w1", agentId: "s1", stage: "working"
        )
        store.merge(approvedRunning)
        #expect(store.needsMeItems.isEmpty)
        #expect(store.filteredItems(by: .inProgress).map(\.id) == ["wi-approve", "wi-running"])

        // Verify WorkflowTaskCard badge tone mapping for all presentation tones
        #expect(WorkflowTaskCard.badgeTone(for: .accent) == .accent)
        #expect(WorkflowTaskCard.badgeTone(for: .warning) == .warning)
        #expect(WorkflowTaskCard.badgeTone(for: .success) == .success)
        #expect(WorkflowTaskCard.badgeTone(for: .danger) == .danger)
        #expect(WorkflowTaskCard.badgeTone(for: .neutral) == .neutral)

        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("跨工作区并发全量查询限制并发 <= 3，403/404 静默跳过，单工作区 500 不阻断其他工作区")
    func loadAllWorkspaceWorkItemsBoundedConcurrencyAndFaultTolerance() async throws {
        let suite = "hc-work-items-all-ws-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let entered = AsyncStream.makeStream(of: String.self)
        let releaseFirstBatch = AsyncStream.makeStream(of: Void.self)
        defer {
            entered.continuation.finish()
            releaseFirstBatch.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let inFlight = LockedBox(0)
        let peakInFlight = LockedBox(0)
        let requestedPaths = LockedBox<[String]>([])
        let gateOpen = LockedBox(false)

        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            let path = request.url?.path ?? ""
            requestedPaths.withLock { $0.append(path) }
            let current = inFlight.withLock { count -> Int in
                count += 1
                return count
            }
            peakInFlight.withLock { peak in
                if current > peak { peak = current }
            }
            entered.continuation.yield(path)
            if !gateOpen.value {
                for await _ in releaseFirstBatch.stream { break }
            }
            inFlight.withLock { $0 -= 1 }

            if path.contains("web:w1") {
                return (200, #"{"items":[{"id":"i1","title":"任务1","status":"open","stage":"working","workspace_jid":"web:w1","updated_at":"2026-12-05T11:00:00Z"}]}"#)
            }
            if path.contains("web:w2") {
                return (403, #"{"error":"forbidden"}"#)
            }
            if path.contains("web:w3") {
                return (200, #"{"items":[{"id":"i3","title":"任务3","status":"ended","stage":"ended","workspace_jid":"web:w3","updated_at":"2026-12-05T12:00:00Z"}]}"#)
            }
            if path.contains("web:w4") {
                return (404, #"{"error":"工作区不存在"}"#)
            }
            if path.contains("web:w5") {
                return (500, #"{"error":"服务繁忙"}"#)
            }
            if path.contains("web:team-known") {
                return (200, #"{"items":[{"id":"i-team","title":"团队审批","status":"open","stage":"approval","workspace_jid":"web:team-known","updated_at":"2026-12-05T11:30:00Z"}]}"#)
            }
            return (200, #"{"items":[]}"#)
        }

        let env = makeEnvironment(defaults: defaults, transport: transport, directory: directory)
        let url = try #require(URL(string: "https://claw.example"))
        let (_, account) = env.replaceSession(serverURL: url.absoluteString, username: "fixture")
        account.store.currentUser = UserPublic(id: "u1", username: "fixture", role: "member")
        account.store.apiClient = account.store.makeAPIClient(baseURL: url, sessionToken: "fixture", enableResponseCache: false)
        account.store.workspaces = [
            WorkspaceGroup(jid: "web:w1", name: "W1", folder: "w1", workMode: "multi"),
            WorkspaceGroup(jid: "web:w2", name: "W2", folder: "w2", workMode: "multi"),
            WorkspaceGroup(jid: "web:w3", name: "W3", folder: "w3", workMode: "multi"),
            WorkspaceGroup(jid: "web:w4", name: "W4", folder: "w4", workMode: "multi"),
            WorkspaceGroup(jid: "web:w5", name: "W5", folder: "w5", workMode: "multi"),
            WorkspaceGroup(jid: "web:single-skip", name: "单任务无项", folder: "s", workMode: "single"),
            WorkspaceGroup(jid: "web:team-known", name: "团队工作区", folder: "t", workMode: "single"),
        ]
        account.workItemsStore.applyOverview([
            WorkItem(id: "i-team", title: "团队审批", status: "open", updatedAt: "2026-12-05T11:30:00Z", workspaceJid: "web:team-known", stage: "approval")
        ])

        let loadTask = Task { await account.loadAllWorkspaceWorkItems(force: true) }
        var iterator = entered.stream.makeAsyncIterator()
        for _ in 0..<3 {
            try #require(await iterator.next() != nil)
        }
        // Bounded concurrency must hold at <= 3 while first batch is parked
        #expect(inFlight.value <= 3)
        #expect(peakInFlight.value <= 3)

        gateOpen.withLock { $0 = true }
        releaseFirstBatch.continuation.finish()
        await loadTask.value

        #expect(peakInFlight.value <= 3)
        #expect(!requestedPaths.value.contains(where: { $0.contains("web:single-skip") }))
        #expect(requestedPaths.value.contains(where: { $0.contains("web:team-known") }))
        // 403 and 404 silently skipped; 500 isolated to w5
        #expect(account.workItemsStore.workspaceErrors["web:w2"] == nil)
        #expect(account.workItemsStore.workspaceErrors["web:w4"] == nil)
        #expect(account.workItemsStore.workspaceErrors["web:w5"]?.contains("服务繁忙") == true)
        #expect(account.workItemsStore.allItems.map(\.id) == ["i3", "i-team", "i1"])
        #expect(!account.workItemsStore.isLoadingAllWorkspaces)

        // Guest role never fetches workspace work items
        let countBeforeGuest = requestedPaths.value.count
        account.store.currentUser = UserPublic(id: "g1", username: "guest", role: "guest")
        await account.loadAllWorkspaceWorkItems(force: true)
        #expect(requestedPaths.value.count == countBeforeGuest)

        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("共享读取中单调用方取消立即返回不取消底层请求；最后等待者取消后后续非强制调用发起新请求")
    func sharedReadCancellationExitsImmediatelyAndEvictsOrphanedRead() async throws {
        let suite = "hc-work-items-cancel-read-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let firstStarted = AsyncStream.makeStream(of: Void.self)
        let firstRelease = AsyncStream.makeStream(of: Void.self)
        let secondStarted = AsyncStream.makeStream(of: Void.self)
        let secondCancelled = AsyncStream.makeStream(of: Void.self)
        defer {
            firstStarted.continuation.finish()
            firstRelease.continuation.finish()
            secondStarted.continuation.finish()
            secondCancelled.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let requestCount = LockedBox(0)
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in
            let seq = requestCount.withLock { c -> Int in
                c += 1
                return c
            }
            if seq == 1 {
                firstStarted.continuation.yield(())
                for await _ in firstRelease.stream { break }
                return (200, #"{"items":[{"id":"shared-ok","title":"共享成功","status":"open","stage":"working","workspace_jid":"web:q"}]}"#)
            }
            if seq == 2 {
                secondStarted.continuation.yield(())
                let park = AsyncStream.makeStream(of: Void.self)
                await withTaskCancellationHandler {
                    for await _ in park.stream { break }
                } onCancel: {
                    park.continuation.finish()
                }
                secondCancelled.continuation.yield(())
                throw CancellationError()
            }
            return (200, #"{"items":[{"id":"fresh-after-cancel","title":"取消后重拉","status":"open","stage":"working","workspace_jid":"web:q"}]}"#)
        }

        let env = makeEnvironment(defaults: defaults, transport: transport, directory: directory)
        let url = try #require(URL(string: "https://claw.example"))
        let (_, account) = env.replaceSession(serverURL: url.absoluteString, username: "fixture")
        account.store.apiClient = account.store.makeAPIClient(baseURL: url, sessionToken: "fixture", enableResponseCache: false)
        account.store.workspaces = [WorkspaceGroup(jid: "web:q", name: "队列", folder: "q", workMode: "multi")]
        account.workItemsStore.throttleInterval = 0

        // Part 1: Two waiters share request #1; cancelling waiter A exits immediately while waiter B finishes cleanly
        let waiterA = Task { await account.loadWorkspaceWorkItems(workspaceJid: "web:q", force: false) }
        var firstStarts = firstStarted.stream.makeAsyncIterator()
        try #require(await firstStarts.next() != nil)

        let waiterB = Task { await account.loadWorkspaceWorkItems(workspaceJid: "web:q", force: false) }
        // Wait deterministically until waiterB has registered onto the shared in-flight read
        for _ in 0..<2000 where account.workItemsStore.activeWaiterCount(for: "web:q") < 2 {
            await Task.yield()
        }
        #expect(account.workItemsStore.activeWaiterCount(for: "web:q") == 2)
        waiterA.cancel()
        await waiterA.value // Must exit immediately even while firstRelease is still parked!
        #expect(account.workItemsStore.itemsByWorkspace["web:q"] == nil)

        firstRelease.continuation.finish()
        await waiterB.value
        #expect(requestCount.value == 1)
        #expect(account.workItemsStore.itemsByWorkspace["web:q"]?.map(\.id) == ["shared-ok"])

        // Part 2: Sole waiter cancels request #2 -> read is evicted immediately, so next force:false issues request #3
        let soleWaiter = Task { await account.loadWorkspaceWorkItems(workspaceJid: "web:q", force: false) }
        var secondStarts = secondStarted.stream.makeAsyncIterator()
        try #require(await secondStarts.next() != nil)
        soleWaiter.cancel()
        await soleWaiter.value
        var secondCancels = secondCancelled.stream.makeAsyncIterator()
        try #require(await secondCancels.next() != nil)

        await account.loadWorkspaceWorkItems(workspaceJid: "web:q", force: false)
        #expect(requestCount.value == 3)
        #expect(account.workItemsStore.itemsByWorkspace["web:q"]?.map(\.id) == ["fresh-after-cancel"])

        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("loadWorkItemsQueue 并发刷新时，团队单任务工作区已流转任务不会因 overview 先清空而消失，且旧缓存安全隔离")
    func loadWorkItemsQueuePreservesTransitionedTeamItemAndSeedsLegacyCacheSafely() async throws {
        let suite = "hc-work-items-queue-race-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }

        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            let path = request.url?.path ?? ""
            if path == "/api/automations" {
                return (200, #"{"automations":[]}"#)
            }
            if path == "/api/work-items" {
                // Item was approved on Web so needs=me now returns empty immediately
                return (200, #"{"items":[]}"#)
            }
            if path == "/api/workspaces/web:team-single/work-items" {
                return (200, #"{"items":[{"id":"wi-team","title":"团队任务","status":"open","stage":"working","workspace_jid":"web:team-single","updated_at":"2026-12-05T12:00:00Z"}]}"#)
            }
            return (200, #"{"items":[]}"#)
        }

        let env = makeEnvironment(defaults: defaults, transport: transport, directory: directory)
        let url = try #require(URL(string: "https://claw.example"))
        let (_, account) = env.replaceSession(serverURL: url.absoluteString, username: "fixture")
        account.store.currentUser = UserPublic(id: "u1", username: "fixture", role: "member")
        account.store.apiClient = account.store.makeAPIClient(baseURL: url, sessionToken: "fixture", enableResponseCache: false)
        account.store.workspaces = [
            WorkspaceGroup(jid: "web:team-single", name: "团队工作区", folder: "team", workMode: "single"),
        ]

        // Legacy TestFlight cache contained ended + working + approval items mixed together
        account.workItemsStore.seedCachedOverview([
            WorkItem(id: "wi-team", title: "团队任务", status: "open", updatedAt: "2026-12-05T11:00:00Z", workspaceJid: "web:team-single", stage: "approval"),
            WorkItem(id: "legacy-ended", title: "旧缓存已结束", status: "ended", updatedAt: "2026-12-05T08:00:00Z", workspaceJid: "web:team-single", stage: "ended"),
        ])
        #expect(account.workItemsStore.needsMeItems.map(\.id) == ["wi-team"])

        await account.loadWorkItemsQueue(force: true)
        #expect(account.workItemsStore.needsMeItems.isEmpty)
        #expect(account.workItemsStore.filteredItems(by: .inProgress).map(\.id) == ["wi-team"])

        await env.closeCurrentSession(reason: .cancelled)?.value
    }
}
