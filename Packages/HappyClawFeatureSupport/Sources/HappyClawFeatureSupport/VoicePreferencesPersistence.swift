import Foundation
import HappyClawCore
import HappyClawKit

/// 保留旧版偏好键和宽松解码，让用户的设备偏好不随账号切换。
public enum VoicePreferencesPersistence {
    public static let defaultsKey = "happyclaw.apple.voice_preferences.v1"

    public static func load(from defaults: UserDefaults) -> HCVoicePreferences {
        HCRetiredVoiceEngineCleanup.runIfNeeded(defaults: defaults)
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(HCVoicePreferences.self, from: data) else {
            return HCVoicePreferences()
        }
        return decoded
    }

    public static func save(_ value: HCVoicePreferences, to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: defaultsKey)
        }
    }
}

/// 退役引擎的旧凭据和模型不再使用；若删除钥匙串项失败，下次启动继续尝试。
public enum HCRetiredVoiceEngineCleanup {
    public static let completedDefaultsKey = "happyclaw.apple.retired_voice_engines_cleaned.v1"
    public static let modelDirectoryName = "HappyClawASRModels"

    public static func runIfNeeded(
        defaults: UserDefaults,
        deleteSecrets: () -> Bool = KeychainStore.deleteRetiredVoiceSecrets,
        removeModelFiles: () -> Void = removeDownloadedModels
    ) {
        guard !defaults.bool(forKey: completedDefaultsKey) else { return }
        let allDeleted = deleteSecrets()
        removeModelFiles()
        if allDeleted {
            defaults.set(true, forKey: completedDefaultsKey)
        }
    }

    public static func removeDownloadedModels() {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let directory = appSupport.appendingPathComponent(modelDirectoryName, isDirectory: true)
        if fm.fileExists(atPath: directory.path) {
            try? fm.removeItem(at: directory)
        }
    }
}
