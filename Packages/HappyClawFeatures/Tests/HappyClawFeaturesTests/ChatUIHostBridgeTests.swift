import Foundation
import Testing
import HappyClawChatUI
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
@testable import HappyClawFeatures

@MainActor
struct ChatUIHostBridgeTests {
    private func makeEnvironment() throws -> (env: AppEnvironment, cleanup: () -> Void) {
        let suite = "chat-ui-host-bridge-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.removePersistentDomain(forName: suite)
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let env = AppEnvironment(
            keychain: InMemoryCredentialStore(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: StubHTTPTransport(),
            stateCacheDirectory: tmp.appendingPathComponent("state", isDirectory: true),
            outboxDirectory: tmp.appendingPathComponent("outbox", isDirectory: true),
            autoRestore: false,
            enableWebSocket: false,
            registerAsActive: false,
            wireSystemServices: false
        )
        return (env, { try? FileManager.default.removeItem(at: tmp) })
    }

    @Test func bridgeReusesStableInstancePerStoreAndForwardsSignedOutDefaults() async throws {
        let (env, cleanup) = try makeEnvironment()
        defer { cleanup() }
        let store = env.activeStore

        let first = ChatUIHostBridge.bridge(for: store)
        let second = ChatUIHostBridge.bridge(for: store)
        #expect(first === second)

        #expect(first.accountToken == "none")
        #expect(first.loginGeneration == store.loginGeneration)
        #expect(first.markdownImageStore == nil)
        #expect(first.taskScope === store.taskScope)

        let data = await first.loadMarkdownImage(.workspace("missing.png"), sessionKey: nil)
        #expect(data == nil)
    }

    @Test func bridgeForwardsToastAndActiveAccountSessionState() throws {
        let (env, cleanup) = try makeEnvironment()
        defer { cleanup() }

        let session = env.enterDemoSession()
        let store = env.activeStore
        let bridge = ChatUIHostBridge.bridge(for: store)

        bridge.showToast("已保存")
        #expect(store.platformToast == "已保存")
        #expect(bridge.accountToken == String(describing: session.id))
        #expect(bridge.markdownImageStore === session.markdownImageStore)
        #expect(bridge.loginGeneration == store.loginGeneration)
        #expect(bridge.taskScope === store.taskScope)

        env.closeCurrentSession(reason: .signOut())
    }

    @Test func bridgeUsesDistinctInstancesForDistinctStores() throws {
        let (envA, cleanupA) = try makeEnvironment()
        let (envB, cleanupB) = try makeEnvironment()
        defer {
            cleanupA()
            cleanupB()
        }

        let bridgeA = ChatUIHostBridge.bridge(for: envA.activeStore)
        let bridgeB = ChatUIHostBridge.bridge(for: envB.activeStore)
        #expect(bridgeA !== bridgeB)
    }
}
