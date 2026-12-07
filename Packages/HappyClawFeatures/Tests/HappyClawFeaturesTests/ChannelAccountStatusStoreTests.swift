import Foundation
import Testing
import HappyClawKit
import HappyClawCore
@testable import HappyClawFeatures

private struct ChannelStatusCredentials: CredentialStoring {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

/// Channel accounts are edited in HappyClaw Web; the app only shows live status pushed over WebSocket.
@MainActor
struct ChannelAccountStatusStoreTests {
    private func makeStore() -> AppStore {
        let defaults = UserDefaults(suiteName: "channel-status-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        return AppStore(
            keychain: ChannelStatusCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            autoRestore: false,
            enableWebSocket: false
        )
    }

    @Test("channel_account_status updates the account in place: set, keep and clear lastError")
    func webSocketStatusUpdatesChannelAccount() throws {
        let store = makeStore()
        store.connectionState = .connected(demo: false)
        store.channelAccounts = [
            ChannelAccountItem(
                id: "acc-feishu",
                provider: "feishu",
                name: "飞书助手",
                status: "disconnected",
                enabled: true,
                transportStatus: "disconnected"
            )
        ]

        store.handleSocketEvent(.channelAccountStatus(accountId: "acc-feishu", transportStatus: "error", lastError: .set("handshake failed"), connectedAt: nil))
        #expect(store.channelAccounts.first { $0.id == "acc-feishu" }?.lastError == "handshake failed")

        store.handleSocketEvent(.channelAccountStatus(accountId: "acc-feishu", transportStatus: "reconnecting", lastError: .unchanged, connectedAt: nil))
        #expect(store.channelAccounts.first { $0.id == "acc-feishu" }?.lastError == "handshake failed")

        store.handleSocketEvent(.channelAccountStatus(accountId: "acc-feishu", transportStatus: "connected", lastError: .clear, connectedAt: "2026-12-07T09:00:00Z"))
        let account = try #require(store.channelAccounts.first { $0.id == "acc-feishu" })
        #expect(account.transportStatus == "connected")
        #expect(account.lastError == nil)
        #expect(account.connectedAt == "2026-12-07T09:00:00Z")
    }
}
