import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures
import HappyClawFeatureSupport

private struct AutomationFixtureCredentials: CredentialStoring {
    func load() -> ServerCredentials? { nil }
    func save(_ credentials: ServerCredentials) throws {}
    func clear() {}
}

private actor AutomationResponseGate {
    private var isReleased = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        await withCheckedContinuation { continuation in
            if isReleased { continuation.resume() }
            else { waiters.append(continuation) }
        }
    }

    func release() {
        isReleased = true
        let pending = waiters
        waiters = []
        for waiter in pending { waiter.resume() }
    }
}

@Suite("账号自动化", .timeLimit(.minutes(1)))
@MainActor
struct AutomationsStoreTests {
    private func makeAccount(defaults: UserDefaults, transport: StubHTTPTransport, cache: URL) throws -> (AppEnvironment, AccountSession) {
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        let url = try #require(URL(string: "https://automations.example.com"))
        let env = AppEnvironment(keychain: AutomationFixtureCredentials(), userDefaults: defaults,
                                 cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
                                 stateCacheDirectory: cache, autoRestore: false, enableWebSocket: false,
                                 registerAsActive: false, wireSystemServices: false)
        let (_, account) = env.replaceSession(serverURL: url.absoluteString, username: "fixture")
        account.store.apiClient = account.store.makeAPIClient(baseURL: url, sessionToken: "fixture", enableResponseCache: false)
        return (env, account)
    }
    private func waitForActionStage(_ condition: @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline, !Task.isCancelled {
            await Task.yield()
        }
        return condition()
    }

    @Test("实时运行终态和已读确认不会被迟到的账本覆盖")
    func automationRunLedgerKeepsLiveStatusAndReadMarker() {
        let store = AutomationsStore()
        store.replaceItems([AutomationItem(id: "job", name: "检查")])
        let first = store.runRevision(id: "job")
        store.recordRun(id: "job", run: AutomationRunRecord(id: "recent", status: "failed"))
        store.markRunsRead(id: "job", runIDs: ["recent"], at: "2026-12-09T01:00:00Z")
        store.applyFetchedRuns([
            AutomationRunRecord(id: "recent", status: "running"),
            AutomationRunRecord(id: "earlier", status: "succeeded"),
            AutomationRunRecord(id: "earlier", status: "running"),
        ], id: "job", startedAt: first)
        #expect(store.runsByID["job"]?.map(\.id) == ["recent", "earlier"])
        #expect(store.runsByID["job"]?.first?.status == "failed")
        #expect(store.runsByID["job"]?.first?.readAt == "2026-12-09T01:00:00Z")
    }

    @Test("已删除的自动化不会被旧列表、迟到的 HTTP 或 WebSocket 运行记录重建")
    func deletedAutomationCannotReappearThroughStaleSnapshots() {
        let store = AutomationsStore()
        let job = AutomationItem(id: "deleted", name: "旧任务")
        store.replaceItems([job])
        let revision = store.runRevision(id: job.id)
        store.recordRun(id: job.id, run: AutomationRunRecord(id: "initial", status: "running"))
        store.recordDeletion(id: job.id)
        store.replaceItems([job])
        store.applyFetchedRuns([AutomationRunRecord(id: "rest", status: "succeeded")], id: job.id, startedAt: revision)
        store.recordRun(id: job.id, run: AutomationRunRecord(id: "socket", status: "failed"))
        #expect(store.items.isEmpty)
        #expect(store.runsByID[job.id] == nil)
    }

    @Test("同账号两个窗口合用一次自动化读取，不预拉工作项")
    func automationOverviewCoalescesAcrossWindows() async throws {
        let suite = "hc-auto-overview-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let started = AsyncStream.makeStream(of: Void.self)
        let joined = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            joined.continuation.finish()
            release.continuation.finish()
            HCStateCache.flush()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cache)
        }
        let paths = LockedBox<[String]>([])
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            paths.withLock { $0.append(request.url?.path ?? "") }
            started.continuation.yield(())
            for await _ in release.stream { break }
            return (200, #"{"automations":[{"id":"a","name":"检查"},{"id":"a","name":"重复"}]}"#)
        }
        let (env, account) = try makeAccount(defaults: defaults, transport: transport, cache: cache)
        let firstScene = env.makeSceneSession()
        let secondScene = env.makeSceneSession()
        #expect(firstScene.accountSession?.automationsStore === secondScene.accountSession?.automationsStore)
        let first = Task { await firstScene.accountSession?.loadAutomations() }
        var arrivals = started.stream.makeAsyncIterator()
        try #require(await arrivals.next() != nil)
        let second = Task {
            joined.continuation.yield(())
            await secondScene.accountSession?.loadAutomations(force: true)
        }
        var joins = joined.stream.makeAsyncIterator()
        try #require(await joins.next() != nil)
        #expect(account.automationsStore.isLoadingOverview)
        #expect(account.taskScope.activeTaskCount == 1)
        release.continuation.finish()
        await first.value
        await second.value
        await account.loadAutomations() // TTL 内再次打开，不重发请求。
        #expect(paths.value == ["/api/automations"])
        #expect(account.automationsStore.items.map(\.name) == ["检查"])
        #expect(!account.automationsStore.isLoadingOverview)
        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("启停失败仅回滚本条；启停成功后读取失败不撤销已确认状态", arguments: [false, true])
    func automationToggleDoesNotOverwriteUnrelatedUpdates(accepted: Bool) async throws {
        let suite = "hc-auto-toggle-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
            HCStateCache.flush()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cache)
        }
        let paths = LockedBox<[String]>([])
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            paths.withLock { $0.append(request.url?.path ?? "") }
            if request.httpMethod == "POST" {
                started.continuation.yield(())
                for await _ in release.stream { break }
                return accepted ? (200, #"{"success":true}"#) : (500, #"{"error":"夹具拒绝"}"#)
            }
            return (503, #"{"error":"列表暂不可用"}"#)
        }
        let (env, account) = try makeAccount(defaults: defaults, transport: transport, cache: cache)
        let model = account.automationsStore
        let job = AutomationItem(id: "a", name: "待暂停", status: "active")
        model.replaceItems([job, AutomationItem(id: "b", name: "旧名称")])
        let pause = Task { await account.toggleAutomation(job) }
        var arrivals = started.stream.makeAsyncIterator()
        try #require(await arrivals.next() != nil)
        let pending = try #require(model.items.first { $0.id == job.id })
        #expect(pending.status == "paused")
        #expect(model.isActing)
        model.replaceItems([pending, AutomationItem(id: "b", name: "最新名称")])
        release.continuation.finish()
        await pause.value

        #expect(model.items.first?.status == (accepted ? "paused" : "active"))
        #expect(model.items.first { $0.id == "b" }?.name == "最新名称")
        #expect(model.actionError?.contains("夹具拒绝") == (accepted ? nil : true))
        #expect(model.overviewError?.contains("列表暂不可用") == (accepted ? true : nil))
        #expect(paths.value == (accepted ? ["/api/automations/a/pause", "/api/automations"] : ["/api/automations/a/pause"]))
        #expect(!model.isActing)
        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("旧启停的失败不能回滚新动作、改写错误或释放新的租约", arguments: [false, true])
    func retiredAutomationActionDoesNotClearCurrentLease(reuseStore: Bool) async throws {
        let suite = "hc-auto-action-lease-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let oldGate = AutomationResponseGate()
        let newGate = AutomationResponseGate()
        defer {
            Task { await oldGate.release(); await newGate.release() }
            HCStateCache.flush()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: cache)
        }
        let writes = LockedBox(0)
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            guard request.httpMethod == "POST", request.url?.path == "/api/automations/same/pause" else {
                return (200, #"{"automations":[{"id":"same","name":"任务","status":"paused"}]}"#)
            }
            let call = writes.withLock { value -> Int in value += 1; return value }
            if call == 1 {
                // 即使客户端取消，仍等待释放，模拟迟到的服务端响应。
                await oldGate.wait()
                return (500, #"{"error":"旧操作失败"}"#)
            }
            await newGate.wait()
            return (200, #"{"success":true}"#)
        }
        let (env, previous) = try makeAccount(defaults: defaults, transport: transport, cache: cache)
        let oldItem = AutomationItem(id: "same", name: "任务", status: "active")
        previous.automationsStore.replaceItems([oldItem])
        let oldDone = LockedBox(false)
        let oldAction = Task {
            defer { oldDone.value = true }
            await previous.toggleAutomation(oldItem)
        }
        try #require(await waitForActionStage { writes.value >= 1 }, "旧启停请求未到达测试传输")
        #expect(previous.automationsStore.isActing)

        let active: AccountSession
        let closing: Task<Void, Never>?
        if reuseStore {
            // 额外覆盖同一个 Store 被显式重置后复用的情况。
            previous.automationsStore.reset()
            active = previous
            closing = nil
        } else {
            let url = try #require(URL(string: "https://automations.example.com"))
            let replacement = env.replaceSession(serverURL: url.absoluteString, username: "replacement")
            active = replacement.next
            closing = replacement.previousClose
            active.store.apiClient = active.store.makeAPIClient(baseURL: url, sessionToken: "replacement", enableResponseCache: false)
        }
        let newItem = AutomationItem(id: "same", name: "任务", status: "enabled")
        active.automationsStore.replaceItems([newItem])
        let newDone = LockedBox(false)
        let newAction = Task {
            defer { newDone.value = true }
            await active.toggleAutomation(newItem)
        }
        try #require(await waitForActionStage { active.automationsStore.isActing }, "新启停未获得租约")

        // 只要求新租约已建立；不让旧响应的释放依赖于新 HTTP 请求先到达。
        await oldGate.release()
        try #require(await waitForActionStage { oldDone.value }, "释放旧响应后动作未结束")
        await oldAction.value
        try #require(await waitForActionStage { writes.value >= 2 }, "新启停请求未到达测试传输")
        #expect(active.automationsStore.isActing)
        #expect(active.automationsStore.items.first?.status == "paused")
        #expect(active.automationsStore.actionError == nil)
        if !reuseStore { #expect(previous.automationsStore.items.isEmpty) }

        await newGate.release()
        try #require(await waitForActionStage { newDone.value }, "释放新响应后动作未结束")
        await newAction.value
        await closing?.value
        #expect(!active.automationsStore.isActing)
        #expect(active.automationsStore.items.first?.status == "paused")
        #expect(active.automationsStore.actionError == nil)
        #expect(writes.value == 2)
        await env.closeCurrentSession(reason: .cancelled)?.value
    }
}
