import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

private struct ManagementCredentials: CredentialStoring {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@Suite("只读智能体目录", .timeLimit(.minutes(1)))
@MainActor
struct ManagementStoreTests {
    private func fixture() throws -> (AccountSession, StubHTTPTransport, () -> Void) {
        let suite = "hc-management-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let url = try #require(URL(string: "https://management.example.com"))
        let transport = StubHTTPTransport()
        let store = AppStore(keychain: ManagementCredentials(), userDefaults: defaults,
                             cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
                             stateCacheDirectory: directory, autoRestore: false, enableWebSocket: false)
        store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "directory-test", transport: transport)
        return (AccountSession(transports: store.transports, store: store), transport, {
            HCStateCache.flush()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        })
    }

    @Test("Guests cannot manage profiles; members can")
    func capabilityPermissionFollowsRole() throws {
        let (account, _, cleanup) = try fixture()
        defer { cleanup() }
        #expect(!account.canManageAgentProfiles)
        account.store.currentUser = UserPublic(id: "guest", username: "guest", role: "guest")
        #expect(!account.canManageAgentProfiles)
        account.store.currentUser = UserPublic(id: "member", username: "member", role: "member")
        #expect(account.canManageAgentProfiles)
    }

    @Test("目录按需加载，合并跨窗口请求，刷新失败保留上一份快照")
    func agentDirectoryLoadsLazilyAndCoalescesWindows() async throws {
        let (account, transport, cleanup) = try fixture()
        let started = AsyncStream.makeStream(of: Void.self)
        let joined = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            joined.continuation.finish()
            release.continuation.finish()
            cleanup()
        }
        let paths = LockedBox<[String]>([])
        transport.statusBodyHandler = { request in
            paths.withLock { $0.append(request.url?.path ?? "") }
            started.continuation.yield(())
            for await _ in release.stream { break }
            return (200, #"{"profiles":[{"id":"a","name":"检查构建","model_summary":"fixture-model"},{"id":"a","name":"重复夹具"}]}"#)
        }
        #expect(paths.value.isEmpty)
        let primary = Task { await account.loadAgentProfiles() }
        var arrivals = started.stream.makeAsyncIterator()
        try #require(await arrivals.next() != nil)
        #expect(account.agentDirectory.isLoading)
        let secondary = Task {
            joined.continuation.yield(())
            await account.loadAgentProfiles(force: true)
        }
        var joins = joined.stream.makeAsyncIterator()
        try #require(await joins.next() != nil)
        release.continuation.finish()
        await primary.value
        await secondary.value
        #expect(paths.value == ["/api/agent-profiles"])
        #expect(account.agentProfiles.map(\.name) == ["检查构建"])
        #expect(account.agentDirectory.filteredProfiles(matching: " FIXTURE-MODEL ").map(\.id) == ["a"])
        #expect(account.agentDirectory.filteredProfiles(matching: "fixture-model", includeModelSummary: false).isEmpty)
        #expect(!account.agentDirectory.isLoading)

        transport.statusBodyHandler = { request in
            paths.withLock { $0.append(request.url?.path ?? "") }
            return (503, #"{"error":"暂不可用"}"#)
        }
        await account.loadAgentProfiles()
        #expect(paths.value == ["/api/agent-profiles"])
        await account.loadAgentProfiles(force: true)
        #expect(paths.value == ["/api/agent-profiles", "/api/agent-profiles"])
        #expect(account.agentDirectory.errorMessage?.contains("暂不可用") == true)
        #expect(account.agentProfiles.map(\.id) == ["a"])
        #expect(!account.agentDirectory.isLoading)
    }

    @Test("传输取消不显示智能体目录加载错误")
    func cancelledAgentDirectoryReadIsSilent() async throws {
        let (account, transport, cleanup) = try fixture()
        defer { cleanup() }
        account.agentDirectory.seed([AgentProfile(id: "cached", name: "缓存目录")])
        transport.statusBodyHandler = { _ in throw URLError(.cancelled) }
        await account.loadAgentProfiles(force: true)
        #expect(account.agentProfiles.map(\.id) == ["cached"])
        #expect(account.agentDirectory.errorMessage == nil)
        #expect(!account.agentDirectory.isLoading)
    }

    @Test("账号关闭后不发布迟到的智能体目录")
    func closedAccountDiscardsLateAgentProfiles() async throws {
        let (account, transport, cleanup) = try fixture()
        let started = AsyncStream.makeStream(of: Void.self)
        let release = AsyncStream.makeStream(of: Void.self)
        defer {
            started.continuation.finish()
            release.continuation.finish()
            cleanup()
        }
        transport.statusBodyHandler = { _ in
            started.continuation.yield(())
            for await _ in release.stream { break }
            return (200, #"{"profiles":[{"id":"old","name":"旧账号智能体"}]}"#)
        }
        let load = Task { await account.loadAgentProfiles() }
        var arrivals = started.stream.makeAsyncIterator()
        try #require(await arrivals.next() != nil)
        let close = account.close(reason: .cancelled)
        release.continuation.finish()
        await load.value
        await close.value
        #expect(account.agentDirectory.profiles.isEmpty)
        #expect(account.agentDirectory.errorMessage == nil)
        #expect(!account.agentDirectory.isLoading)
    }
}
