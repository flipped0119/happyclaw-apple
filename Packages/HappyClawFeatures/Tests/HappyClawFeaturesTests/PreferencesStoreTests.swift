import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import Testing
@testable import HappyClawFeatures

private struct PreferencesTestCloud: KeyValueCloudStoring {
    let operationCount = LockedBox(0)
    private let storage = InMemoryKeyValueCloudStore()

    func data(forKey key: String) -> Data? {
        operationCount.withLock { $0 += 1 }
        return storage.data(forKey: key)
    }

    func set(_ data: Data?, forKey key: String) {
        operationCount.withLock { $0 += 1 }
        storage.set(data, forKey: key)
    }

    func synchronize() -> Bool {
        operationCount.withLock { $0 += 1 }
        return storage.synchronize()
    }
}

private struct PreferencesTestKeychain: CredentialStoring {
    let syncChanges = LockedBox<[Bool]>([])
    func load() -> ServerCredentials? { nil }
    func save(_ credentials: ServerCredentials) throws {}
    func clear() {}
    func setSynchronizable(_ enabled: Bool) throws { syncChanges.withLock { $0.append(enabled) } }
}

@MainActor
struct PreferencesStoreTests {
    @Test("临时会话既不写真实云与钥匙串，也不改变原同步开关", arguments: [false, true])
    func ephemeralPreferencesNeverTouchCloudOrKeychain(initiallyEnabled: Bool) async throws {
        let suite = "hc-ephemeral-prefs-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        defaults.set(true, forKey: PreferencesStore.iCloudSyncEnabledKey)
        defaults.set(initiallyEnabled, forKey: PreferencesStore.iCloudKeychainEnabledKey)
        let cloud = PreferencesTestCloud()
        let keychain = PreferencesTestKeychain()
        let env = AppEnvironment(keychain: keychain, userDefaults: defaults, cloudStore: cloud,
                                 autoRestore: false, enableWebSocket: false, registerAsActive: false, wireSystemServices: false)
        let before = cloud.operationCount.value
        #expect(before > 0)
        let demo = env.enterDemoSession()
        #expect(demo.isEphemeral)
        env.preferences.appearance.appearanceMode = .dark
        env.preferences.iCloudKeychainEnabled = !initiallyEnabled
        env.preferences.syncWithCloudNow()
        #expect(cloud.operationCount.value == before)
        #expect(keychain.syncChanges.value.isEmpty)
        #expect(env.preferences.iCloudKeychainEnabled == initiallyEnabled)
        #expect((defaults.object(forKey: PreferencesStore.iCloudKeychainEnabledKey) as? Bool) == initiallyEnabled)
        #expect(demo.store.platformToast?.contains("当前会话不能修改") == true)
        #expect(demo.store.sharedData.preferences === env.preferences)
        await env.closeCurrentSession(reason: .cancelled)?.value
        let reloaded = PreferencesStore(userDefaults: defaults, cloudStore: cloud)
        #expect(env.preferences.iCloudKeychainEnabled == initiallyEnabled)
        #expect(reloaded.iCloudKeychainEnabled == initiallyEnabled)
    }
}
