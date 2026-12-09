import Foundation
import HappyClawCore
import Testing
@testable import HappyClawFeatures

@MainActor
struct PreferencesStoreTests {
    @Test("旧语音偏好保留语言并兼容退役引擎，编辑后沿用原存储键")
    func preferencesStorePreservesLegacyVoicePreferences() throws {
        let suite = "hc-device-prefs-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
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
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        let legacy = AppearancePreferences(colorScheme: .midnight, appearanceMode: .dark)
        defaults.set(try JSONEncoder().encode(legacy), forKey: "happyclaw.ios.appearance.v1")
        defaults.set(2_000.0, forKey: "happyclaw.ios.appearance_updated_at.v1")
        let store = PreferencesStore(userDefaults: defaults, now: { Date(timeIntervalSince1970: 1_000) })
        #expect(store.appearance == legacy)
        #expect(store.appearanceUpdatedAt == 2_000)
        var outgoingChanges = 0
        store.onLocalAppearanceChange = { outgoingChanges += 1 }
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
}
