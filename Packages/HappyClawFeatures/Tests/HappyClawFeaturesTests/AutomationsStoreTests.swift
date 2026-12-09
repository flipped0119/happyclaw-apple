import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

private struct AutomationFixtureCredentials: CredentialStoring {
    func load() -> ServerCredentials? { nil }
    func save(_ credentials: ServerCredentials) throws {}
    func clear() {}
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
        let defaults = try #require(UserDefaults(suiteName: suite))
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
        let defaults = try #require(UserDefaults(suiteName: suite))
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
}
