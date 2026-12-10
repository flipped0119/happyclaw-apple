import Foundation
@testable import HappyClawKit
import Security
import Testing

/// RFC-0001 R0-6.5: a Keychain that cannot be read yet is not a signed-out device.
@Suite("Credential read tri-state (#98)")
struct CredentialReadResultTests {
    /// Every query fails the way Security.framework does before the first unlock after boot.
    private final class BeforeFirstUnlockBacking: KeychainSecItemBacking, @unchecked Sendable {
        func add(_ query: [String: Any]) -> OSStatus { errSecInteractionNotAllowed }
        func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus { errSecInteractionNotAllowed }
        func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?) { (errSecInteractionNotAllowed, nil) }
        func delete(_ query: [String: Any]) -> OSStatus { errSecInteractionNotAllowed }
        func createUserPresenceAccessControl(protection: CFTypeRef) -> (SecAccessControl?, OSStatus) { (nil, errSecInteractionNotAllowed) }
    }

    /// App Lock account: no unprotected item, protected item blocked by data protection.
    private final class ProtectedOnlyLockedBacking: KeychainSecItemBacking, @unchecked Sendable {
        func add(_ query: [String: Any]) -> OSStatus { errSecInteractionNotAllowed }
        func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus { errSecInteractionNotAllowed }
        func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?) {
            let account = query[kSecAttrAccount as String] as? String
            return (account == KeychainStore.protectedAccount ? errSecInteractionNotAllowed : errSecItemNotFound, nil)
        }
        func delete(_ query: [String: Any]) -> OSStatus { errSecItemNotFound }
        func createUserPresenceAccessControl(protection: CFTypeRef) -> (SecAccessControl?, OSStatus) { (nil, errSecInteractionNotAllowed) }
    }

    @Test("an App Lock account with only a locked protected item reads as .unavailable")
    func protectedOnlyLockedIsUnavailable() {
        let store = KeychainStore(service: "io.happyclaw.ios.tri-state", backing: ProtectedOnlyLockedBacking())
        #expect(store.readCredentials(authenticationContext: nil) == .unavailable(errSecInteractionNotAllowed))
    }

    @Test("errSecInteractionNotAllowed reads as .unavailable, not .absent")
    func interactionNotAllowedIsUnavailable() {
        let store = KeychainStore(service: "io.happyclaw.ios.tri-state", backing: BeforeFirstUnlockBacking())
        #expect(store.readCredentials(authenticationContext: nil) == .unavailable(errSecInteractionNotAllowed))
        #expect(store.readCredentials(authenticationContext: nil).credentials == nil)
    }

    @Test("an empty Keychain reads as .absent and a saved item as .found")
    func absentAndFound() throws {
        let backing = MockKeychainBacking()
        let store = KeychainStore(service: "io.happyclaw.ios.tri-state", backing: backing)
        #expect(store.readCredentials(authenticationContext: nil) == .absent)
        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok")
        try store.save(creds, synchronizable: false)
        #expect(store.readCredentials(authenticationContext: nil) == .found(creds))
    }
}
