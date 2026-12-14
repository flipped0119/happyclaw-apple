import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

private struct UsageFixtureCredentials: CredentialStoring {
    func load() -> ServerCredentials? { nil }
    func save(_ credentials: ServerCredentials) throws {}
    func clear() {}
}

@Suite("只读用量摘要", .timeLimit(.minutes(1)))
@MainActor
struct UsageSummaryScreenModelTests {
    private func makeAccount(transport: StubHTTPTransport, defaults: UserDefaults) throws -> AccountSession {
        let url = try #require(URL(string: "https://usage.example.com"))
        let store = AppStore(keychain: UsageFixtureCredentials(), userDefaults: defaults,
                             cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
                             autoRestore: false, enableWebSocket: false)
        store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "usage-test", transport: transport)
        return AccountSession(transports: store.transports, store: store)
    }

    @Test("打开页面才请求，刷新失败保留摘要，重试可恢复")
    func usageLoadsLazilyAndKeepsSnapshotOnFailure() async throws {
        let suite = "hc-usage-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let transport = StubHTTPTransport()
        let requests = LockedBox(0)
        transport.statusBodyHandler = { request in
            requests.withLock { $0 += 1 }
            #expect(request.url?.path == "/api/usage/stats")
            return (200, #"{"totalTokens":1234,"totalRequests":2}"#)
        }
        let account = try makeAccount(transport: transport, defaults: defaults)
        let model = UsageSummaryScreenModel()
        #expect(requests.value == 0)
        await model.load(for: account)
        #expect(model.summary?.totalTokens == 1234)
        #expect(model.errorMessage == nil)
        #expect(!model.isLoading)
        await model.load(for: account)
        #expect(requests.value == 1)

        transport.statusBodyHandler = { _ in (503, #"{"error":"暂不可用"}"#) }
        await model.load(for: account, force: true)
        #expect(model.summary?.totalTokens == 1234)
        #expect(model.errorMessage?.contains("暂不可用") == true)
        #expect(!model.isLoading)
        transport.statusBodyHandler = { _ in (200, #"{"totalTokens":5678,"totalRequests":3}"#) }
        await model.load(for: account, force: true)
        #expect(model.summary?.totalTokens == 5678)
        #expect(model.errorMessage == nil)
    }

    @Test("缺少摘要端点时不显示加载错误或反复探测")
    func missingUsageEndpointFallsBackSilently() async throws {
        let suite = "hc-usage-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let requests = LockedBox(0)
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in
            requests.withLock { $0 += 1 }
            return (404, #"{"error":"Not found"}"#)
        }
        let account = try makeAccount(transport: transport, defaults: defaults)
        let model = UsageSummaryScreenModel()
        await model.load(for: account)
        await model.load(for: account)
        #expect(requests.value == 1)
        #expect(model.summary == nil)
        #expect(model.errorMessage == nil)
        #expect(!model.isLoading)
    }

    @Test("取消中的用量请求不显示错误或保留加载状态", arguments: [false, true])
    func cancelledUsageRequestIsSilent(cancelTask: Bool) async throws {
        let suite = "hc-usage-cancelled-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
        }
        let transport = StubHTTPTransport()
        transport.statusBodyHandler = { _ in
            started.continuation.yield(())
            for await _ in release.stream { break }
            if !cancelTask { throw URLError(.cancelled) }
            return (503, #"{"error":"迟到的错误"}"#)
        }
        let account = try makeAccount(transport: transport, defaults: defaults)
        let model = UsageSummaryScreenModel()
        let request = Task { await model.load(for: account) }
        var arrivals = started.stream.makeAsyncIterator()
        try #require(await arrivals.next() != nil)
        #expect(model.isLoading)
        if cancelTask { request.cancel() }
        release.continuation.finish()
        await request.value

        #expect(model.summary == nil)
        #expect(model.errorMessage == nil)
        #expect(!model.isLoading)
    }

    @Test("切换账号后不显示旧账号迟到的用量摘要")
    func lateUsageResponseCannotOverwriteNewAccount() async throws {
        let suite = "hc-usage-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
            defaults.removePersistentDomain(forName: suite)
        }
        let oldTransport = StubHTTPTransport()
        oldTransport.statusBodyHandler = { _ in
            started.continuation.yield(())
            for await _ in release.stream { break }
            return (200, #"{"totalTokens":100}"#)
        }
        let newTransport = StubHTTPTransport()
        newTransport.statusBodyHandler = { _ in (200, #"{"totalTokens":200}"#) }
        let previous = try makeAccount(transport: oldTransport, defaults: defaults)
        let replacement = try makeAccount(transport: newTransport, defaults: defaults)
        let model = UsageSummaryScreenModel()
        let pending = Task { await model.load(for: previous) }
        var arrivals = started.stream.makeAsyncIterator()
        try #require(await arrivals.next() != nil)
        pending.cancel()
        await model.load(for: replacement)
        release.continuation.finish()
        await pending.value
        #expect(model.accountID == replacement.id)
        #expect(model.summary?.totalTokens == 200)
        #expect(model.errorMessage == nil)
        #expect(!model.isLoading)
    }
}
