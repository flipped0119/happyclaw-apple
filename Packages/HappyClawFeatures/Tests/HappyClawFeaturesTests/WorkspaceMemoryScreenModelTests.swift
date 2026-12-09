import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

private struct MemoryFixtureCredentials: CredentialStoring {
    func load() -> ServerCredentials? { nil }
    func save(_ credentials: ServerCredentials) throws {}
    func clear() {}
}

@Suite("工作区记忆按需读取", .timeLimit(.minutes(1)))
@MainActor
struct WorkspaceMemoryScreenModelTests {
    private func makeAccount(transport: StubHTTPTransport, defaults: UserDefaults) throws -> AccountSession {
        let url = try #require(URL(string: "https://memory.example.com"))
        let store = AppStore(
            keychain: MemoryFixtureCredentials(), userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
            autoRestore: false, enableWebSocket: false
        )
        store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "fixture", transport: transport)
        return AccountSession(transports: store.transports, store: store)
    }

    @Test("打开才加载记忆，同一工作区刷新失败保留快照")
    func workspaceMemoryLoadsOnDemandAndKeepsSnapshotOnFailure() async throws {
        let suite = "hc-workspace-memory-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let requests = LockedBox(0)
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            requests.withLock { $0 += 1 }
            #expect(request.url?.path.removingPercentEncoding == "/api/memory/workspaces/web:alpha/items")
            return (200, #"{"items":[{"id":"mem","title":"当前工作区"},{"id":"mem","title":"重复项"}]}"#)
        }
        let account = try makeAccount(transport: transport, defaults: defaults)
        let model = WorkspaceMemoryScreenModel()
        #expect(requests.value == 0)
        await model.load(for: account, workspaceJid: "web:alpha")
        #expect(requests.value == 1)
        #expect(model.items.map(\.title) == ["当前工作区"])
        #expect(!model.isLoading)

        transport.statusBodyHandler = { _ in (503, #"{"error":"暂不可用"}"#) }
        await model.load(for: account, workspaceJid: "web:alpha")
        #expect(model.items.map(\.id) == ["mem"])
        #expect(model.errorMessage?.contains("暂不可用") == true)
        #expect(!model.isLoading)
    }

    @Test("切换工作区或同一工作区的账号后不接收旧快照", arguments: [false, true])
    func workspaceMemoryDoesNotCrossScope(switchAccount: Bool) async throws {
        let suite = "hc-workspace-memory-switch-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
        }
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            if request.url?.path.removingPercentEncoding == "/api/memory/workspaces/web:alpha/items" {
                started.continuation.yield(())
                for await _ in release.stream { break }
                return (200, #"{"items":[{"id":"old"}]}"#)
            }
            return (200, #"{"items":[{"id":"new"}]}"#)
        }
        let account = try makeAccount(transport: transport, defaults: defaults)
        let model = WorkspaceMemoryScreenModel()
        let pending = Task { await model.load(for: account, workspaceJid: "web:alpha") }
        var arrivals = started.stream.makeAsyncIterator()
        try #require(await arrivals.next() != nil)
        let nextAccount: AccountSession
        let nextWorkspace: String
        if switchAccount {
            let replacement = StubHTTPTransport()
            replacement.statusBodyHandler = { _ in (200, #"{"items":[{"id":"new"}]}"#) }
            nextAccount = try makeAccount(transport: replacement, defaults: defaults)
            nextWorkspace = "web:alpha"
        } else {
            nextAccount = account
            nextWorkspace = "web:beta"
        }
        let close = switchAccount ? account.close(reason: .cancelled) : nil
        await model.load(for: nextAccount, workspaceJid: nextWorkspace)
        release.continuation.finish()
        await pending.value
        await close?.value
        #expect(model.target?.accountID == nextAccount.id)
        #expect(model.target?.workspaceJid == nextWorkspace)
        #expect(model.items.map(\.id) == ["new"])
        #expect(model.errorMessage == nil)
        #expect(!model.isLoading)
    }

    @Test("旧端点安静降级，失败可重试，手动刷新可以重新探测", arguments: [404, 405, 500])
    func workspaceMemoryMissingRouteAndRetry(status: Int) async throws {
        let suite = "hc-workspace-memory-retry-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let requests = LockedBox(0)
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in
            requests.withLock { $0 += 1 }
            return (status, #"{"error":"暂不可用"}"#)
        }
        let account = try makeAccount(transport: transport, defaults: defaults)
        let model = WorkspaceMemoryScreenModel()
        await model.load(for: account, workspaceJid: "web:alpha")
        #expect(model.items.isEmpty)
        #expect((model.errorMessage != nil) == (status == 500))
        await model.load(for: account, workspaceJid: "web:alpha")
        #expect(requests.value == (status == 500 ? 2 : 1))
        transport.statusBodyHandler = { _ in (200, #"{"items":[{"id":"recovered"}]}"#) }
        await model.load(for: account, workspaceJid: "web:alpha", force: true)
        #expect(model.items.map(\.id) == ["recovered"])
        #expect(model.errorMessage == nil)
        #expect(!model.isLoading)
    }

    @Test("服务端搜索不阻止离开再回到同一工作区时读取完整列表")
    func workspaceMemorySearchDoesNotReplaceFutureUnfilteredReads() async throws {
        let suite = "hc-workspace-memory-search-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { request in
            switch request.url?.path.removingPercentEncoding {
            case "/api/memory/workspaces/web:alpha/items/search":
                let components = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
                #expect(components?.queryItems == [.init(name: "q", value: "过滤")])
                return (200, #"{"hits":[{"item":{"id":"filtered"}}]}"#)
            case "/api/memory/workspaces/web:beta/items":
                return (200, #"{"items":[{"id":"beta"}]}"#)
            default:
                return (200, #"{"items":[{"id":"alpha"}]}"#)
            }
        }
        let account = try makeAccount(transport: transport, defaults: defaults)
        let model = WorkspaceMemoryScreenModel()
        await model.load(for: account, workspaceJid: "web:alpha", query: "过滤", force: true)
        #expect(model.items.map(\.id) == ["filtered"])
        await model.load(for: account, workspaceJid: "web:beta")
        #expect(model.items.map(\.id) == ["beta"])
        await model.load(for: account, workspaceJid: "web:alpha")
        #expect(model.items.map(\.id) == ["alpha"])
    }
}
