import Foundation
import Security

extension KeychainStore {
    private static let retiredVoiceSecretsService = "io.happyclaw.apple.voice-secrets"
    private static let retiredVoiceSecretsAccounts = ["openai_compatible_asr_api_key", "doubao_sauc_access_key"]

    public static func deleteRetiredVoiceSecrets() -> Bool {
        deleteRetiredVoiceSecrets(backing: SystemKeychainSecItemBacking())
    }

    /// Attempt both deletions even if one fails. Missing items are already clean on retry.
    public static func deleteRetiredVoiceSecrets(backing: any KeychainSecItemBacking) -> Bool {
        var allDeleted = true
        for account in retiredVoiceSecretsAccounts {
            let status = backing.delete([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: retiredVoiceSecretsService,
                kSecAttrAccount as String: account,
            ])
            if status != errSecSuccess && status != errSecItemNotFound {
                allDeleted = false
            }
        }
        return allDeleted
    }
}
