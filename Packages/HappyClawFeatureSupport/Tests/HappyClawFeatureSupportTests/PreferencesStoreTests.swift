import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatureSupport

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

    @Test("未落盘且默认从钥匙串推导为开启时，显式关闭会持久化为 false 不再回弹")
    func preferencesStorePersistsExplicitKeychainOptOutWhenDefaultIsTrue() throws {
        let suite = "hc-keychain-optout-\(UUID())"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)

        // Legacy state: no UserDefaults entry yet, but keychain reports a synchronizable profile.
        #expect(defaults.object(forKey: PreferencesStore.iCloudKeychainEnabledKey) == nil)
        let preferences = PreferencesStore(userDefaults: defaults, defaultKeychainSync: true)
        #expect(preferences.iCloudKeychainEnabled)

        var applied: Bool?
        preferences.changeKeychainSync = { applied = $0 }
        preferences.iCloudKeychainEnabled = false

        #expect(applied == false)
        #expect(!preferences.iCloudKeychainEnabled)
        #expect((defaults.object(forKey: PreferencesStore.iCloudKeychainEnabledKey) as? Bool) == false)

        // Even if keychain still reports synchronizable on next launch, explicit opt-out wins.
        let restarted = PreferencesStore(userDefaults: defaults, defaultKeychainSync: true)
        #expect(!restarted.iCloudKeychainEnabled)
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

        let available = PreferencesStore(userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore())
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
}
