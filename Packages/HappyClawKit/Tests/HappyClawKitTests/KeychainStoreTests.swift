import Foundation
@testable import HappyClawKit
import Security
import Testing

/// In-memory `KeychainSecItemBacking` simulating Security.framework behavior including
/// `kSecAttrSynchronizable`, `kSecAttrAccessGroup`, `kSecAttrAccessControl` (userPresence),
/// `kSecUseAuthenticationContext`, and simulated entitlement errors (`errSecMissingEntitlement`).
final class MockKeychainBacking: KeychainSecItemBacking, @unchecked Sendable {
    struct Key: Hashable {
        let service: String
        let account: String
        let accessGroup: String
        let synchronizable: Bool
    }

    struct Record {
        var data: Data
        var accessible: String?
        var generic: Data?
        var requiresUserPresence: Bool
        var usesDataProtectionKeychain: Bool
    }

    private let lock = NSLock()
    var items: [Key: Record] = [:]
    var addFailure: OSStatus?
    var accessControlAddStatusOverride: OSStatus?
    var requireAuthContextForProtectedRead: Bool = true
    var validAuthContextMarker: ObjectIdentifier?
    var interactiveProtectedReadCount: Int = 0
    var deletedQueries: [[String: Any]] = []
    var deleteStatuses: [OSStatus] = []
    var lastAddedQueries: [[String: Any]] = []
    var lastCopiedQueries: [[String: Any]] = []

    func add(_ query: [String: Any]) -> OSStatus {
        lock.withLock {
            lastAddedQueries.append(query)
            if let addFailure { return addFailure }
            let requiresUP = query[kSecAttrAccessControl as String] != nil
            if requiresUP {
                // Security.framework rejects combining kSecAttrAccessControl and kSecAttrAccessible.
                if query[kSecAttrAccessible as String] != nil {
                    return errSecParam
                }
                if let override = accessControlAddStatusOverride {
                    return override
                }
            }
            guard let key = makeKey(from: query),
                  let data = query[kSecValueData as String] as? Data else {
                return errSecParam
            }
            if items[key] != nil {
                return errSecDuplicateItem
            }
            items[key] = Record(
                data: data,
                accessible: query[kSecAttrAccessible as String] as? String,
                generic: query[kSecAttrGeneric as String] as? Data,
                requiresUserPresence: requiresUP,
                usesDataProtectionKeychain: (query[kSecUseDataProtectionKeychain as String] as? Bool) ?? false
            )
            return errSecSuccess
        }
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus {
        lock.withLock {
            guard let key = makeKey(from: query),
                  var record = items[key],
                  let data = attributes[kSecValueData as String] as? Data else {
                return errSecItemNotFound
            }
            record.data = data
            if let accessible = attributes[kSecAttrAccessible as String] as? String {
                record.accessible = accessible
            }
            if let generic = attributes[kSecAttrGeneric as String] as? Data {
                record.generic = generic
            }
            items[key] = record
            return errSecSuccess
        }
    }

    func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?) {
        lock.withLock {
            lastCopiedQueries.append(query)
            guard let key = makeKey(from: query), let record = items[key] else {
                return (errSecItemNotFound, nil)
            }
            let returnData = (query[kSecReturnData as String] as? Bool) ?? false
            let returnAttributes = (query[kSecReturnAttributes as String] as? Bool) ?? false
            if returnAttributes && !returnData {
                var attrs: [String: Any] = [kSecAttrAccount as String: key.account]
                if let generic = record.generic {
                    attrs[kSecAttrGeneric as String] = generic
                }
                return (errSecSuccess, attrs as NSDictionary)
            }
            if record.requiresUserPresence && requireAuthContextForProtectedRead {
                let authUI = query[kSecUseAuthenticationUI as String] as? String
                if authUI == (kSecUseAuthenticationUISkip as String) {
                    return (errSecItemNotFound, nil)
                }
                guard let ctx = query[kSecUseAuthenticationContext as String] as AnyObject? else {
                    interactiveProtectedReadCount += 1
                    return (errSecInteractionNotAllowed, nil)
                }
                if let expected = validAuthContextMarker, ObjectIdentifier(ctx) != expected {
                    return (errSecAuthFailed, nil)
                }
            }
            return (errSecSuccess, record.data as NSData)
        }
    }

    func delete(_ query: [String: Any]) -> OSStatus {
        lock.withLock {
            deletedQueries.append(query)
            if !deleteStatuses.isEmpty { return deleteStatuses.removeFirst() }
            guard let service = query[kSecAttrService as String] as? String,
                  let account = query[kSecAttrAccount as String] as? String else {
                return errSecParam
            }
            let accessGroup = (query[kSecAttrAccessGroup as String] as? String) ?? ""
            let syncValue = query[kSecAttrSynchronizable as String]
            var deleted = false
            for key in Array(items.keys) where key.service == service && key.account == account && key.accessGroup == accessGroup {
                if let syncString = syncValue as? String, syncString == (kSecAttrSynchronizableAny as String) {
                    items.removeValue(forKey: key)
                    deleted = true
                } else if let syncBool = syncValue as? Bool, key.synchronizable == syncBool {
                    items.removeValue(forKey: key)
                    deleted = true
                }
            }
            return deleted ? errSecSuccess : errSecItemNotFound
        }
    }

    func createUserPresenceAccessControl(protection: CFTypeRef) -> (SecAccessControl?, OSStatus) {
        var error: Unmanaged<CFError>?
        let control = SecAccessControlCreateWithFlags(
            kCFAllocatorDefault,
            protection,
            .userPresence,
            &error
        )
        return (control, control == nil ? errSecParam : errSecSuccess)
    }

    private func makeKey(from query: [String: Any]) -> Key? {
        guard let service = query[kSecAttrService as String] as? String,
              let account = query[kSecAttrAccount as String] as? String,
              let sync = query[kSecAttrSynchronizable as String] as? Bool else {
            return nil
        }
        let accessGroup = (query[kSecAttrAccessGroup as String] as? String) ?? ""
        return Key(service: service, account: account, accessGroup: accessGroup, synchronizable: sync)
    }
}

private final class DummyAuthContext {}

struct KeychainStoreTests {
    @Test func retiredVoiceSecretsUseOnlyTheTwoLegacyQueries() throws {
        let backing = MockKeychainBacking()
        backing.deleteStatuses = [errSecSuccess, errSecSuccess]
        #expect(KeychainStore.deleteRetiredVoiceSecrets(backing: backing))
        let queries = try #require(backing.deletedQueries as? [[String: String]])
        let expected = ["openai_compatible_asr_api_key", "doubao_sauc_access_key"].map { account in
            [
                kSecClass as String: kSecClassGenericPassword as String,
                kSecAttrService as String: "io.happyclaw.apple.voice-secrets",
                kSecAttrAccount as String: account,
            ]
        }
        #expect(queries == expected)
    }

    @Test func missingRetiredVoiceSecretsCountAsDeleted() {
        let backing = MockKeychainBacking()
        backing.deleteStatuses = [errSecItemNotFound, errSecItemNotFound]
        #expect(KeychainStore.deleteRetiredVoiceSecrets(backing: backing))
        #expect(backing.deletedQueries.count == 2)
    }

    @Test func retiredVoiceSecretFailureStillAttemptsTheSecondAccount() {
        let backing = MockKeychainBacking()
        backing.deleteStatuses = [errSecInteractionNotAllowed, errSecSuccess]
        #expect(!KeychainStore.deleteRetiredVoiceSecrets(backing: backing))
        let accounts = backing.deletedQueries.compactMap { $0[kSecAttrAccount as String] as? String }
        #expect(accounts == ["openai_compatible_asr_api_key", "doubao_sauc_access_key"])
    }

    @Test("Credential queries stay strictly device-local while synced profile queries use iCloud Keychain safely")
    func keychainSynchronizableQueries() throws {
        let store = KeychainStore(service: "io.happyclaw.ios.unit-tests", backing: MockKeychainBacking())
        let sampleData = Data("{\"ok\":true}".utf8)

        // 5.7: Credential save queries ALWAYS force synchronizable=false and ThisDeviceOnly.
        let localSave = store.makeSaveQuery(data: sampleData, synchronizable: true)
        #expect((localSave[kSecAttrSynchronizable as String] as? Bool) == false)
        #expect((localSave[kSecAttrAccessible as String] as? String) == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
        #expect((localSave[kSecAttrService as String] as? String) == "io.happyclaw.ios.unit-tests")
        #expect((localSave[kSecValueData as String] as? Data) == sampleData)

        let localCF = localSave as CFDictionary
        let localPtr = try #require(CFDictionaryGetValue(localCF, Unmanaged.passUnretained(kSecAttrSynchronizable).toOpaque()))
        let localRef = Unmanaged<AnyObject>.fromOpaque(localPtr).takeUnretainedValue()
        #expect(CFGetTypeID(localRef) == CFBooleanGetTypeID())
        #expect(CFEqual(localRef, kCFBooleanFalse))

        // Synced profile query uses synchronizable=true (serverURL + username only, never tokens).
        let profileSave = store.makeSaveSyncedProfileQuery(data: sampleData)
        #expect((profileSave[kSecAttrSynchronizable as String] as? Bool) == true)
        #expect((profileSave[kSecAttrAccessible as String] as? String) == (kSecAttrAccessibleAfterFirstUnlock as String))
        #expect((profileSave[kSecAttrAccount as String] as? String) == KeychainStore.syncedProfileAccount)
        let profileCF = profileSave as CFDictionary
        let profilePtr = try #require(CFDictionaryGetValue(profileCF, Unmanaged.passUnretained(kSecAttrSynchronizable).toOpaque()))
        let profileRef = Unmanaged<AnyObject>.fromOpaque(profilePtr).takeUnretainedValue()
        #expect(CFGetTypeID(profileRef) == CFBooleanGetTypeID())
        #expect(CFEqual(profileRef, kCFBooleanTrue))

        let syncedLoad = store.makeLoadSyncedProfileQuery()
        #expect((syncedLoad[kSecAttrSynchronizable as String] as? Bool) == true)
        #expect((syncedLoad[kSecReturnData as String] as? Bool) == true)
        #expect((syncedLoad[kSecMatchLimit as String] as? String) == (kSecMatchLimitOne as String))

        let localLoad = store.makeLoadQuery(synchronizable: false)
        #expect((localLoad[kSecAttrSynchronizable as String] as? Bool) == false)

        let deleteQuery = store.makeDeleteQuery()
        #expect((deleteQuery[kSecAttrSynchronizable as String] as? String) == (kSecAttrSynchronizableAny as String))
    }

    @Test("Shared extension keychain scopes save/load/delete queries to its access group; primary store stays unscoped")
    func keychainAccessGroupScoping() {
        let shared = KeychainStore(
            service: "io.happyclaw.shared.unit-tests",
            accessGroup: "TEAM.io.happyclaw.ios.shared",
            backing: MockKeychainBacking()
        )
        let data = Data("{}".utf8)
        for query in [
            shared.makeSaveQuery(data: data, synchronizable: false),
            shared.makeLoadQuery(synchronizable: false),
            shared.makeDeleteQuery(),
            shared.makeProtectedExistenceQuery(),
        ] {
            #expect((query[kSecAttrAccessGroup as String] as? String) == "TEAM.io.happyclaw.ios.shared")
        }
        let primary = KeychainStore(service: "io.happyclaw.ios.unit-tests", backing: MockKeychainBacking())
        for query in [
            primary.makeSaveQuery(data: data, synchronizable: false),
            primary.makeLoadQuery(synchronizable: false),
            primary.makeDeleteQuery(),
            primary.makeSaveSyncedProfileQuery(data: data),
        ] {
            #expect(query[kSecAttrAccessGroup as String] == nil)
        }
    }

    @Test("Extension keychain access group validation fails closed on unsigned Simulator builds and malformed prefixes")
    func extensionAccessGroupValidation() {
        // Signed main app & Share Extension (default and custom bundle IDs)
        #expect(
            KeychainStore.validatedExtensionAccessGroup(
                in: ["HappyClawKeychainGroup": "ABCDE12345.io.happyclaw.ios.shared"],
                bundleIdentifier: "io.happyclaw.ios"
            ) == "ABCDE12345.io.happyclaw.ios.shared"
        )
        #expect(
            KeychainStore.validatedExtensionAccessGroup(
                in: ["HappyClawKeychainGroup": "ABCDE12345.io.happyclaw.ios.shared"],
                bundleIdentifier: "io.happyclaw.ios.share"
            ) == "ABCDE12345.io.happyclaw.ios.shared"
        )
        #expect(
            KeychainStore.validatedExtensionAccessGroup(
                in: [
                    "HappyClawKeychainGroup": "TEAM123456.com.example.claw.shared",
                    "NSExtension": ["NSExtensionPointIdentifier": "com.apple.share-services"]
                ],
                bundleIdentifier: "com.example.claw.ext"
            ) == "TEAM123456.com.example.claw.shared"
        )

        // Unsigned/ad-hoc Simulator build where $(AppIdentifierPrefix) expands to empty string
        #expect(
            KeychainStore.validatedExtensionAccessGroup(
                in: ["HappyClawKeychainGroup": "io.happyclaw.ios.shared"],
                bundleIdentifier: "io.happyclaw.ios"
            ) == nil
        )
        #expect(
            KeychainStore.validatedExtensionAccessGroup(
                in: ["HappyClawKeychainGroup": "io.happyclaw.ios.shared"],
                bundleIdentifier: "io.happyclaw.ios.share"
            ) == nil
        )

        // Unexpanded placeholders, empty values, malformed team prefix, or mismatched bundle ID
        #expect(KeychainStore.validatedExtensionAccessGroup(in: nil, bundleIdentifier: "io.happyclaw.ios") == nil)
        #expect(KeychainStore.validatedExtensionAccessGroup(in: ["HappyClawKeychainGroup": ""], bundleIdentifier: "io.happyclaw.ios") == nil)
        #expect(KeychainStore.validatedExtensionAccessGroup(in: ["HappyClawKeychainGroup": "$(AppIdentifierPrefix)io.happyclaw.ios.shared"], bundleIdentifier: "io.happyclaw.ios") == nil)
        #expect(KeychainStore.validatedExtensionAccessGroup(in: ["HappyClawKeychainGroup": "A.B.io.happyclaw.ios.shared"], bundleIdentifier: "io.happyclaw.ios") == nil)
        #expect(KeychainStore.validatedExtensionAccessGroup(in: ["HappyClawKeychainGroup": "ABCDE12345.com.other.app.shared"], bundleIdentifier: "io.happyclaw.ios") == nil)
        #expect(KeychainStore.validatedExtensionAccessGroup(in: ["HappyClawKeychainGroup": "ABCDE12345.io.happyclaw.ios.shared"], bundleIdentifier: nil) == nil)
    }

    @Test("Dual-item split: lock-state item stays non-biometric in shared access group while protected credentials enforce userPresence")
    func dualItemKeychainSplitsLockStateAndProtectedCredentials() throws {
        let backing = MockKeychainBacking()
        let lockStore = KeychainAppLockStore(
            service: KeychainAppLockStore.defaultSharedService,
            accessGroup: "TEAM123456.io.happyclaw.ios.shared",
            backing: backing
        )
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expectedLockState = HCAppLockState(enabled: true, delaySeconds: 60, lastActiveAt: now)
        try lockStore.save(expectedLockState)

        // Lock-state item query must use AfterFirstUnlockThisDeviceOnly, no SecAccessControl, synchronizable=false, shared access group.
        let lockAddQuery = try #require(backing.lastAddedQueries.last)
        #expect((lockAddQuery[kSecAttrAccessible as String] as? String) == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
        #expect(lockAddQuery[kSecAttrAccessControl as String] == nil)
        #expect((lockAddQuery[kSecAttrSynchronizable as String] as? Bool) == false)
        #expect((lockAddQuery[kSecAttrAccessGroup as String] as? String) == "TEAM123456.io.happyclaw.ios.shared")
        #expect(lockStore.load() == expectedLockState)

        // Protected credential item enforces SecAccessControl(.userPresence), removes unprotected plaintext copy,
        // and refuses unauthenticated reads while allowing reads with a verified context.
        let credStore = KeychainStore(
            service: "io.happyclaw.shared.credentials",
            accessGroup: "TEAM123456.io.happyclaw.ios.shared",
            allowDeviceOnlyFallback: false,
            backing: backing
        )
        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "secret-tok-1")
        try credStore.save(creds, synchronizable: false, requireUserPresence: false)
        #expect(credStore.loadUnprotected() == creds)
        #expect(credStore.hasProtectedCredentials == false)

        let outcome = try credStore.saveWithOutcome(creds, synchronizable: false, requireUserPresence: true)
        #expect(outcome == .userPresenceProtected)
        // Plaintext item must be gone; protected item exists without triggering auth prompt on existence check.
        #expect(credStore.loadUnprotected() == nil)
        #expect(credStore.hasProtectedCredentials == true)

        let protectedAddQuery = try #require(backing.lastAddedQueries.last)
        #expect(protectedAddQuery[kSecAttrAccessControl as String] != nil)
        #expect(protectedAddQuery[kSecAttrAccessible as String] == nil)
        #expect((protectedAddQuery[kSecAttrSynchronizable as String] as? Bool) == false)
        #expect((protectedAddQuery[kSecUseDataProtectionKeychain as String] as? Bool) == true)

        // Reading without an authenticated context fails closed.
        #expect(credStore.loadProtected(authenticationContext: nil) == nil)

        // Reading with a verified context returns the stored credentials.
        let authContext = DummyAuthContext()
        backing.validAuthContextMarker = ObjectIdentifier(authContext)
        #expect(credStore.loadProtected(authenticationContext: authContext) == creds)
        #expect(credStore.load(authenticationContext: authContext) == creds)
    }

    @Test("Protected credential save falls back safely on primary store when entitlement missing, but fails closed on extension store")
    func protectedCredentialFallbackAndExtensionFailClosed() throws {
        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "secret-tok-2")

        // 1. Primary store (allowDeviceOnlyFallback: true) falls back to WhenUnlockedThisDeviceOnly without losing session.
        let primaryBacking = MockKeychainBacking()
        primaryBacking.accessControlAddStatusOverride = errSecMissingEntitlement
        let primary = KeychainStore(
            service: "io.happyclaw.ios",
            allowDeviceOnlyFallback: true,
            backing: primaryBacking
        )
        let outcome = try primary.saveWithOutcome(creds, synchronizable: false, requireUserPresence: true)
        #expect(outcome == .deviceOnlyFallback(errSecMissingEntitlement))
        #expect(primary.loadUnprotected() == creds)
        let fallbackKey = MockKeychainBacking.Key(
            service: "io.happyclaw.ios",
            account: KeychainStore.unprotectedAccount,
            accessGroup: "",
            synchronizable: false
        )
        #expect(primaryBacking.items[fallbackKey]?.accessible == (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String))

        // 2. Extension store (allowDeviceOnlyFallback: false) clears plaintext and throws when userPresence is unsupported.
        let extBacking = MockKeychainBacking()
        let ext = KeychainStore(
            service: "io.happyclaw.shared.credentials",
            accessGroup: "TEAM123456.io.happyclaw.ios.shared",
            allowDeviceOnlyFallback: false,
            backing: extBacking
        )
        try ext.save(creds, synchronizable: false, requireUserPresence: false)
        #expect(ext.loadUnprotected() == creds)

        extBacking.accessControlAddStatusOverride = errSecMissingEntitlement
        #expect(throws: NSError.self) {
            try ext.save(creds, synchronizable: false, requireUserPresence: true)
        }
        // Fail-closed: plaintext token in extension access group must be cleared.
        #expect(ext.loadUnprotected() == nil)
        #expect(ext.hasProtectedCredentials == false)
    }

    @Test("5.7: iCloud Keychain syncs server URL + username only and startup migration purges legacy iCloud tokens")
    func iCloudSyncNeverStoresTokenAndMigrationPurgesLegacyToken() throws {
        let backing = MockKeychainBacking()
        let store = KeychainStore(service: "io.happyclaw.ios", backing: backing)
        let legacyCreds = ServerCredentials(
            serverURL: "https://claw.example.com",
            username: "alice",
            sessionToken: "legacy-icloud-secret-token"
        )

        // Seed a legacy pre-#115 iCloud-synced credential item containing the session token.
        let legacyKey = MockKeychainBacking.Key(
            service: "io.happyclaw.ios",
            account: KeychainStore.unprotectedAccount,
            accessGroup: "",
            synchronizable: true
        )
        backing.items[legacyKey] = MockKeychainBacking.Record(
            data: try JSONEncoder().encode(legacyCreds),
            accessible: kSecAttrAccessibleAfterFirstUnlock as String,
            requiresUserPresence: false,
            usesDataProtectionKeychain: false
        )

        // Startup migration must preserve credentials locally (ThisDeviceOnly), sync only profile to iCloud,
        // and delete the legacy iCloud token item.
        let result = store.migrateLegacySynchronizableCredentials()
        let expectedProfile = SyncedServerProfile(serverURL: "https://claw.example.com", username: "alice")
        #expect(result == .migratedToLocalAndPurgedICloudToken(expectedProfile))
        #expect(backing.items[legacyKey] == nil)
        #expect(store.loadUnprotected() == legacyCreds)
        #expect(store.loadSyncedProfile() == expectedProfile)
        #expect(store.isSynchronizableStored == true)

        // Verify NO synchronizable item in Keychain contains the session token anywhere in its raw bytes.
        for (key, record) in backing.items where key.synchronizable {
            let text = String(data: record.data, encoding: .utf8) ?? ""
            #expect(!text.contains("legacy-icloud-secret-token"))
            #expect(!text.contains("sessionToken"))
        }

        // Subsequent migration call is idempotent.
        #expect(store.migrateLegacySynchronizableCredentials() == .notNeeded)

        // Saving new credentials with synchronizable=true still keeps token strictly local.
        let rotatedCreds = ServerCredentials(
            serverURL: "https://claw.example.com",
            username: "alice",
            sessionToken: "rotated-device-only-token"
        )
        try store.save(rotatedCreds, synchronizable: true)
        #expect(store.loadUnprotected() == rotatedCreds)
        #expect(store.loadSyncedProfile() == expectedProfile)
        for (key, record) in backing.items where key.synchronizable {
            let text = String(data: record.data, encoding: .utf8) ?? ""
            #expect(!text.contains("rotated-device-only-token"))
        }

        // If a stale iCloud token reappears while local credentials already exist, migration purges it without overwriting local.
        backing.items[legacyKey] = MockKeychainBacking.Record(
            data: try JSONEncoder().encode(legacyCreds),
            accessible: kSecAttrAccessibleAfterFirstUnlock as String,
            requiresUserPresence: false,
            usesDataProtectionKeychain: false
        )
        #expect(store.migrateLegacySynchronizableCredentials() == .purgedICloudTokenKeptLocal(expectedProfile))
        #expect(backing.items[legacyKey] == nil)
        #expect(store.loadUnprotected() == rotatedCreds)
    }

    @Test("HCAppLockState evaluates grace periods, clock rollback fail-closed, and strictest merges")
    func appLockStateEvaluationAndMerging() {
        let base = Date(timeIntervalSince1970: 1_800_000_000)

        #expect(HCAppLockState(enabled: false, delaySeconds: 0, lastActiveAt: nil).requiresAuthentication(at: base) == false)
        #expect(HCAppLockState(enabled: true, delaySeconds: 0, lastActiveAt: base).requiresAuthentication(at: base) == true)
        #expect(HCAppLockState(enabled: true, delaySeconds: 60, lastActiveAt: nil).requiresAuthentication(at: base) == true)
        #expect(HCAppLockState(enabled: true, delaySeconds: 60, lastActiveAt: base).requiresAuthentication(at: base.addingTimeInterval(59)) == false)
        #expect(HCAppLockState(enabled: true, delaySeconds: 60, lastActiveAt: base).requiresAuthentication(at: base.addingTimeInterval(60)) == true)
        // Wall-clock rollback (now < lastActiveAt) must fail closed.
        #expect(HCAppLockState(enabled: true, delaySeconds: 60, lastActiveAt: base).requiresAuthentication(at: base.addingTimeInterval(-10)) == true)

        let strict = HCAppLockState.strictest(
            HCAppLockState(enabled: true, delaySeconds: 300, lastActiveAt: base.addingTimeInterval(20)),
            HCAppLockState(enabled: true, delaySeconds: 60, lastActiveAt: base)
        )
        #expect(strict == HCAppLockState(enabled: true, delaySeconds: 60, lastActiveAt: base))

        let disabledVsEnabled = HCAppLockState.strictest(
            HCAppLockState(enabled: false, delaySeconds: 300, lastActiveAt: nil),
            HCAppLockState(enabled: true, delaySeconds: 0, lastActiveAt: nil)
        )
        #expect(disabledVsEnabled == HCAppLockState(enabled: true, delaySeconds: 0, lastActiveAt: nil))
    }

    @Test("loadProtected with nil context enforces kSecUseAuthenticationUISkip and never triggers interactive reads or deletes items")
    func loadProtectedWithoutContextIsNonInteractiveAndPreservesItems() throws {
        let backing = MockKeychainBacking()
        let store = KeychainStore(service: "io.happyclaw.ios", backing: backing)
        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok-non-interactive")

        try store.save(creds, synchronizable: false, requireUserPresence: true)
        #expect(store.hasProtectedCredentials == true)

        let nilQuery = store.makeLoadProtectedQuery(authenticationContext: nil)
        #expect((nilQuery[kSecUseAuthenticationUI as String] as? String) == (kSecUseAuthenticationUISkip as String))
        #expect(nilQuery[kSecUseAuthenticationContext as String] == nil)

        #expect(store.loadProtected(authenticationContext: nil) == nil)
        #expect(store.load() == nil)
        #expect(backing.interactiveProtectedReadCount == 0)
        #expect(store.hasProtectedCredentials == true)

        // Attempting to downgrade without an evaluated LAContext fails closed and leaves protected credentials intact.
        #expect(throws: NSError.self) {
            try store.setUserPresenceProtection(false, authenticationContext: nil)
        }
        #expect(backing.interactiveProtectedReadCount == 0)
        #expect(store.hasProtectedCredentials == true)
    }

    @Test("errSecParam is NOT treated as environment-unsupported and never silently falls back to unprotected storage")
    func errSecParamDoesNotSilentlyFallbackToUnprotected() {
        let backing = MockKeychainBacking()
        backing.accessControlAddStatusOverride = errSecParam
        let store = KeychainStore(service: "io.happyclaw.ios", allowDeviceOnlyFallback: true, backing: backing)
        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "tok-param")

        #expect(throws: NSError.self) {
            try store.save(creds, synchronizable: false, requireUserPresence: true)
        }
        #expect(store.loadUnprotected() == nil)
        #expect(store.hasProtectedCredentials == false)
    }

    @Test("setSynchronizable(true) syncs serverURL and username from non-interactive protected metadata when App Lock is enabled")
    func setSynchronizableSyncsProfileMetadataWhileAppLockProtected() throws {
        let backing = MockKeychainBacking()
        let store = KeychainStore(service: "io.happyclaw.ios", backing: backing)
        let creds = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "secret-protected-tok")

        try store.save(creds, synchronizable: false, requireUserPresence: true)
        #expect(store.loadUnprotected() == nil)
        #expect(store.loadSyncedProfile() == nil)
        #expect(store.hasProtectedCredentials == true)

        try store.setSynchronizable(true)
        #expect(backing.interactiveProtectedReadCount == 0)
        #expect(store.loadSyncedProfile() == SyncedServerProfile(serverURL: "https://claw.example.com", username: "alice"))

        for (key, record) in backing.items where key.synchronizable {
            let text = String(data: record.data, encoding: .utf8) ?? ""
            #expect(!text.contains("secret-protected-tok"))
            #expect(!text.contains("sessionToken"))
        }
    }

    @Test("CompositeAppLockStateStore surfaces mirror write errors instead of silently swallowing them")
    func compositeAppLockStorePropagatesMirrorSaveFailure() throws {
        struct MirrorWriteError: Error {}
        final class FailingAppLockStateStore: AppLockStateStoring, Sendable {
            func load() -> HCAppLockState? { nil }
            func save(_ state: HCAppLockState) throws { throw MirrorWriteError() }
            func clear() {}
        }

        let backing = MockKeychainBacking()
        let primary = KeychainAppLockStore(service: KeychainAppLockStore.defaultPrimaryService, backing: backing)
        let composite = CompositeAppLockStateStore(primary: primary, mirror: FailingAppLockStateStore())
        let state = HCAppLockState(enabled: true, delaySeconds: 0, lastActiveAt: nil)

        #expect(throws: MirrorWriteError.self) {
            try composite.save(state)
        }
        // Primary store still persisted its authoritative copy even though mirror error was surfaced.
        #expect(primary.load() == state)
    }

    @Test func appLockSaveReportsEachDestination() {
        let a = MockKeychainBacking()
        let b = MockKeychainBacking()
        let primary = KeychainAppLockStore(backing: a)
        let mirror = KeychainAppLockStore(backing: b)
        let store = CompositeAppLockStateStore(primary: primary, mirror: mirror)
        let state = HCAppLockState(enabled: true)
        let primaryIssue = AppLockStorePersistenceIssue.primaryWriteFailed(
            NSError(domain: NSOSStatusErrorDomain, code: Int(errSecParam)).localizedDescription
        )
        let mirrorIssue = AppLockStorePersistenceIssue.sharedMirrorWriteFailed(
            NSError(domain: NSOSStatusErrorDomain, code: Int(errSecMissingEntitlement)).localizedDescription
        )
        a.addFailure = errSecParam
        b.addFailure = errSecMissingEntitlement
        #expect(primary.saveWithResult(state) == .failed(issues: [primaryIssue]))
        #expect(store.saveWithResult(state) == .failed(issues: [primaryIssue, mirrorIssue]))
        b.addFailure = nil
        #expect(store.saveWithResult(state) == .partiallyPersisted(issues: [primaryIssue]))
        #expect(mirror.load() == state)
        a.addFailure = nil
        b.addFailure = errSecMissingEntitlement
        #expect(store.saveWithResult(state) == .partiallyPersisted(issues: [mirrorIssue]))
        #expect(primary.load() == state)
        b.addFailure = nil
        #expect(primary.saveWithResult(state) == .persisted)
        #expect(store.saveWithResult(state) == .persisted)
        #expect(store.loadWithStatus() == AppLockStoreLoadResult(state: state, isConverged: true, convergenceIssues: []))

        // Diverged destinations report which destination requires convergence.
        mirror.clear()
        let mirrorDiverged = store.loadWithStatus()
        #expect(mirrorDiverged.state == state)
        #expect(!mirrorDiverged.isConverged)
        #expect(mirrorDiverged.convergenceIssues.count == 1)
        if case .sharedMirrorWriteFailed = mirrorDiverged.convergenceIssues.first {} else {
            Issue.record("Expected sharedMirrorWriteFailed, got \(mirrorDiverged.convergenceIssues)")
        }

        #expect(store.saveWithResult(state) == .persisted)
        primary.clear()
        let primaryDiverged = store.loadWithStatus()
        #expect(primaryDiverged.state == state)
        #expect(!primaryDiverged.isConverged)
        #expect(primaryDiverged.convergenceIssues.count == 1)
        if case .primaryWriteFailed = primaryDiverged.convergenceIssues.first {} else {
            Issue.record("Expected primaryWriteFailed, got \(primaryDiverged.convergenceIssues)")
        }
    }
}
