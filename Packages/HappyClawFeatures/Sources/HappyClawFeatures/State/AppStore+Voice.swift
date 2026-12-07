import Foundation
import Security
import HappyClawCore
import HappyClawKit

/// One-time cleanup for the retired dictation engines (OpenAI-compatible, Doubao, on-device offline):
/// removes their third-party keys from the Keychain and the downloaded on-device model files.
/// Runs at launch until every Keychain delete succeeds, then never again.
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

@MainActor
extension AppStore {
    static let voicePreferencesDefaultsKey = "happyclaw.apple.voice_preferences.v1"
    static func loadVoicePreferences(from defaults: UserDefaults) -> HCVoicePreferences {
        HCRetiredVoiceEngineCleanup.runIfNeeded(defaults: defaults)
        guard let data = defaults.data(forKey: voicePreferencesDefaultsKey),
              let decoded = try? JSONDecoder().decode(HCVoicePreferences.self, from: data) else {
            return HCVoicePreferences()
        }
        return decoded
    }

    func saveVoicePreferences() {
        if let data = try? JSONEncoder().encode(voicePreferences) {
            userDefaults.set(data, forKey: Self.voicePreferencesDefaultsKey)
        }
    }

    public func refreshServerAudioTranscribeStatus() async {
        let generation = loginGeneration
        guard !isDemoMode, let client = apiClient else {
            serverAudioTranscribeStatus = AudioTranscribeStatus(configured: false, model: nil)
            return
        }
        let status = await client.fetchAudioTranscribeStatus()
        guard isCurrentGeneration(generation) else { return }
        serverAudioTranscribeStatus = status
    }

    public func transcribeAudioOnServer(
        wavData: Data,
        language: String?,
        prompt: String?
    ) async throws -> AudioTranscribeResponse {
        guard let client = apiClient else {
            throw HappyClawAPIError.unauthorized
        }
        return try await client.transcribeAudioOnServer(
            wavData: wavData,
            filename: "dictation.wav",
            language: language,
            prompt: prompt
        )
    }
}
