import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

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
}
