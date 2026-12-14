import Foundation
import HappyClawCore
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
    @Test("旧语音偏好保留语言并兼容退役引擎，编辑后沿用原存储键")
    func preferencesStorePreservesLegacyVoicePreferences() throws {
        let suite = "hc-device-prefs-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        defaults.set(Data(#"{"engine":"retired-fixture","language":"en"}"#.utf8), forKey: "happyclaw.apple.voice_preferences.v1")

        let store = PreferencesStore(userDefaults: defaults)
        #expect(store.voicePreferences.engine == .serverAuto)
        #expect(store.voicePreferences.language == "en")
        #expect(store.voicePreferences.promptHotwords.isEmpty)

        store.voicePreferences.engine = .appleSystem
        store.voicePreferences.promptHotwords = "Swift"
        let restarted = PreferencesStore(userDefaults: defaults)
        #expect(restarted.voicePreferences == store.voicePreferences)
        #expect(VoicePreferencesPersistence.load(from: defaults) == store.voicePreferences)
    }

    @Test("设备时钟回拨后外观仍能抵御旧云快照，接受远端更新不触发再次上传")
    func preferencesStoreKeepsAppearanceUpdateOrder() throws {
        let suite = "hc-appearance-prefs-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        let legacy = AppearancePreferences(colorScheme: .midnight, appearanceMode: .dark)
        defaults.set(try JSONEncoder().encode(legacy), forKey: "happyclaw.ios.appearance.v1")
        defaults.set(2_000.0, forKey: "happyclaw.ios.appearance_updated_at.v1")
        let store = PreferencesStore(userDefaults: defaults, now: { Date(timeIntervalSince1970: 1_000) })
        #expect(store.appearance == legacy)
        #expect(store.appearanceUpdatedAt == 2_000)
        var outgoingChanges = 0
        store.onLocalChange = { outgoingChanges += 1 }
        store.appearance.colorScheme = .teal
        let localStamp = store.appearanceUpdatedAt
        #expect(localStamp > 2_000)
        #expect(outgoingChanges == 1)

        store.applySyncedAppearance(legacy, updatedAt: 2_000)
        #expect(store.appearance.colorScheme == .teal)
        let remote = AppearancePreferences(colorScheme: .porcelain, appearanceMode: .light)
        store.applySyncedAppearance(remote, updatedAt: 3_000)
        #expect(store.appearance == remote)
        #expect(store.appearanceUpdatedAt == 3_000)
        #expect(outgoingChanges == 1)

        let restarted = PreferencesStore(userDefaults: defaults)
        #expect(restarted.appearance == remote)
        #expect(restarted.appearanceUpdatedAt == 3_000)
    }

    @Test("授权失败时钥匙串同步开关和旧存储值保持不变，允许重试")
    func preferencesStoreRollsBackFailedKeychainChange() throws {
        let suite = "hc-keychain-prefs-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        defaults.set(false, forKey: "happyclaw.ios.icloud_keychain_enabled.v1")
        let preferences = PreferencesStore(userDefaults: defaults)
        var errorMessage: String?
        preferences.onKeychainSyncError = { errorMessage = $0 }
        preferences.changeKeychainSync = { _ in
            throw NSError(domain: "fixture", code: 1, userInfo: [NSLocalizedDescriptionKey: "夹具拒绝写入"])
        }
        preferences.iCloudKeychainEnabled = true
        #expect(!preferences.iCloudKeychainEnabled)
        #expect(!defaults.bool(forKey: "happyclaw.ios.icloud_keychain_enabled.v1"))
        #expect(errorMessage?.contains("夹具拒绝") == true)

        var applied: Bool?
        preferences.changeKeychainSync = { applied = $0 }
        preferences.iCloudKeychainEnabled = true
        #expect(applied == true)
        #expect(PreferencesStore(userDefaults: defaults).iCloudKeychainEnabled)
    }

    @Test("没有 KVS 能力时保留同步选项但不触发云请求")
    func preferencesStoreDoesNotRequestUnavailableCloud() throws {
        let suite = "hc-cloud-disabled-prefs-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        defaults.set(false, forKey: "happyclaw.ios.icloud_sync_enabled.v1")
        let offline = PreferencesStore(userDefaults: defaults)
        var requests: [Bool] = []
        offline.onCloudSyncRequested = { requests.append($0) }
        offline.iCloudSyncEnabled = true
        offline.syncWithCloudNow()
        #expect(!offline.isCloudSyncAvailable)
        #expect(!offline.iCloudSyncEnabled)
        #expect(requests.isEmpty)
        #expect(defaults.bool(forKey: "happyclaw.ios.icloud_sync_enabled.v1"))

        let available = PreferencesStore(userDefaults: defaults, cloudStore: PreferencesTestCloud())
        #expect(available.iCloudSyncEnabled)
        available.onCloudSyncRequested = { requests.append($0) }
        available.syncWithCloudNow()
        #expect(requests == [true])
    }

    @Test("服务器书签沿用原键，删除后旧快照不会复活，主动重新添加可以恢复")
    func deviceBookmarksKeepTombstonesAndAllowExplicitReAdd() throws {
        let suite = "hc-server-bookmark-prefs-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        let time: TimeInterval = 50_000
        let prefs = PreferencesStore(userDefaults: defaults, now: { Date(timeIntervalSince1970: time) })
        let url = "https://bookmarks.example.com"
        prefs.recordServerBookmark(serverURL: url, username: "saved")
        let entry = try #require(prefs.savedServerBookmarks.first)
        #expect(defaults.data(forKey: "happyclaw.ios.server_bookmarks.v1") != nil)
        prefs.removeServerBookmark(entry)

        let merged = CloudSyncEngine.merge(
            local: CloudSyncSnapshot(bookmarks: prefs.savedServerBookmarks, bookmarkDeletions: prefs.bookmarkDeletions),
            remote: CloudSyncSnapshot(bookmarks: [entry]), now: time
        )
        #expect(merged.bookmarks.isEmpty)
        prefs.applySyncedBookmarks(merged.bookmarks, deletions: merged.bookmarkDeletions ?? [:])
        prefs.recordServerBookmark(serverURL: url, username: "new")
        let restarted = PreferencesStore(userDefaults: defaults)
        #expect(restarted.savedServerBookmarks.map(\.username) == ["new"])
    }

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
