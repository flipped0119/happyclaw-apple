import Foundation
import Observation
import HappyClawCore

/// 进程级设备偏好由 AppEnvironment 持有，账号和窗口不会复制这份状态。
@MainActor
@Observable
public final class PreferencesStore {
    @ObservationIgnored private let userDefaults: UserDefaults

    public var voicePreferences: HCVoicePreferences {
        didSet {
            if oldValue != voicePreferences { VoicePreferencesPersistence.save(voicePreferences, to: userDefaults) }
        }
    }

    init(userDefaults: UserDefaults) {
        self.userDefaults = userDefaults
        self.voicePreferences = VoicePreferencesPersistence.load(from: userDefaults)
    }
}
