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
}
