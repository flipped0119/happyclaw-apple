import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

private struct ChannelStatusCredentials: CredentialStoring {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@MainActor
struct ChannelAccountStatusStoreTests {
    @Test("渠道推送仍可接收，但不会刷新只在 Web 提供的管理数据")
    func channelStatusDoesNotRequestWebOnlyDomains() async throws {
        let suite = "hc-channel-status-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let requests = LockedBox<[String]>([])
        let transport = StubHTTPTransport { request in
            requests.withLock { $0.append(request.url?.path ?? "") }
            return StubHTTPTransport.response(for: request, body: "{}")
        }
        let url = try #require(URL(string: "https://channels.example.com"))
        let store = AppStore(keychain: ChannelStatusCredentials(), userDefaults: defaults,
                             cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
                             autoRestore: false, enableWebSocket: false)
        store.connectionState = .connected(demo: false)
        store.apiClient = HappyClawAPIClient(baseURL: url, sessionToken: "channel-test", transport: transport)
        await store.handleSocketEventCommitted(.channelAccountStatus(
            accountId: "unknown", transportStatus: "connected", lastError: .clear, connectedAt: nil
        ))
        let queuedRefreshes = Array(store.socketSyncTasks.values)
        #expect(queuedRefreshes.isEmpty)
        for task in queuedRefreshes { await task.value }
        #expect(requests.value.isEmpty)
    }
}
