import Foundation
import HappyClawCore
import Security

/// 保留旧版偏好键和宽松解码，让用户的设备偏好不随账号切换。
enum VoicePreferencesPersistence {
    static let defaultsKey = "happyclaw.apple.voice_preferences.v1"

    static func load(from defaults: UserDefaults) -> HCVoicePreferences {
        HCRetiredVoiceEngineCleanup.runIfNeeded(defaults: defaults)
        guard let data = defaults.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(HCVoicePreferences.self, from: data) else {
            return HCVoicePreferences()
        }
        return decoded
    }

    static func save(_ value: HCVoicePreferences, to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: defaultsKey)
        }
    }
}

/// 退役引擎的旧凭据和模型不再使用；若删除钥匙串项失败，下次启动继续尝试。
enum HCRetiredVoiceEngineCleanup {
    static let completedDefaultsKey = "happyclaw.apple.retired_voice_engines_cleaned.v1"
    static let keychainService = "io.happyclaw.apple.voice-secrets"
    static let keychainAccounts = ["openai_compatible_asr_api_key", "doubao_sauc_access_key"]
    static let modelDirectoryName = "HappyClawASRModels"

    static func runIfNeeded(
        defaults: UserDefaults,
        deleteSecret: (_ service: String, _ account: String) -> Bool = deleteKeychainItem,
        removeModelFiles: () -> Void = removeDownloadedModels
    ) {
        guard !defaults.bool(forKey: completedDefaultsKey) else { return }
        var allDeleted = true
        for account in keychainAccounts where !deleteSecret(keychainService, account) {
            allDeleted = false
        }
        removeModelFiles()
        if allDeleted {
            defaults.set(true, forKey: completedDefaultsKey)
        }
    }

    static func deleteKeychainItem(service: String, account: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        let status = SecItemDelete(query as CFDictionary)
        return status == errSecSuccess || status == errSecItemNotFound
    }

    static func removeDownloadedModels() {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let directory = appSupport.appendingPathComponent(modelDirectoryName, isDirectory: true)
        if fm.fileExists(atPath: directory.path) {
            try? fm.removeItem(at: directory)
        }
    }
}
