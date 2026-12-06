import Foundation
import Security
import HappyClawCore
import HappyClawKit

/// Keychain helper dedicated to voice ASR secrets (OpenAI-compatible API key & Doubao Access Key)
/// so sensitive tokens never touch UserDefaults or iCloud KVS.
public enum HCVoiceSecretStore {
    private static let service = "io.happyclaw.apple.voice-secrets"

    public static func load(account: String) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let str = String(data: data, encoding: .utf8) else {
            return ""
        }
        return str
    }

    public static func save(_ value: String, account: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else { return }
        var attrs = query
        attrs[kSecValueData as String] = data
        attrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(attrs as CFDictionary, nil)
    }
}

@MainActor
extension AppStore {
    static let voicePreferencesDefaultsKey = "happyclaw.apple.voice_preferences.v1"
    static let openAIASRKeyAccount = "openai_compatible_asr_api_key"
    static let doubaoAccessKeyAccount = "doubao_sauc_access_key"

    static func loadVoicePreferences(from defaults: UserDefaults) -> HCVoicePreferences {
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

    public var openAIASRApiKey: String {
        get { HCVoiceSecretStore.load(account: Self.openAIASRKeyAccount) }
        set { HCVoiceSecretStore.save(newValue, account: Self.openAIASRKeyAccount) }
    }

    public var doubaoASRAccessKey: String {
        get { HCVoiceSecretStore.load(account: Self.doubaoAccessKeyAccount) }
        set { HCVoiceSecretStore.save(newValue, account: Self.doubaoAccessKeyAccount) }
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
