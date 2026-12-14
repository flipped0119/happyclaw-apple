import Foundation
import HappyClawCore
import HappyClawFeatures
import HappyClawKit
import Testing
@testable import HappyClaw

private final class AppTargetCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerCredentials?

    init(_ initial: ServerCredentials? = nil) {
        self.stored = initial
    }

    func save(_ credentials: ServerCredentials) throws {
        lock.withLock { stored = credentials }
    }

    func load() -> ServerCredentials? {
        lock.withLock { stored }
    }

    func clear() {
        lock.withLock { stored = nil }
    }
}

@Suite("HappyClaw iOS App Integration")
@MainActor
struct HappyClawAppTests {
    @Test("App Target 的演示会话加载工作区、智能体和自动化")
    func appStoreDemoBootstrap() throws {
        let suiteName = "io.happyclaw.app.tests.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(true, forKey: "happyclaw.apple.retired_voice_engines_cleaned.v1")
        let environment = AppEnvironment(keychain: AppTargetCredentialStore(), userDefaults: defaults,
                                         cloudStore: InMemoryKeyValueCloudStore(), autoRestore: false,
                                         enableWebSocket: false, registerAsActive: false, wireSystemServices: false)
        let account = environment.enterDemoSession()
        let store = account.store

        #expect(store.connectionState == .connected(demo: true))
        #expect(store.selectedTab == .chat)
        #expect(store.workspaces.count >= 2)
        #expect(!account.agentProfiles.isEmpty)
        #expect(!account.automationsStore.items.isEmpty)
    }

    @Test("Model switch and reset work cleanly on active session")
    func demoModelSwitchAndReset() async throws {
        let suiteName = "io.happyclaw.app.tests.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppStore(keychain: AppTargetCredentialStore(), userDefaults: defaults, autoRestore: false)
        store.enterDemoMode()

        let option = try #require(store.activeModelOptions.first)
        await store.selectModel(option, effort: "medium")
        #expect(store.activeModelSummary.model == option.model)
        #expect(store.activeModelSummary.isCustomSelection == true)

        await store.resetModelToDefault()
        #expect(store.activeModelSummary.isCustomSelection == false)
    }
}
