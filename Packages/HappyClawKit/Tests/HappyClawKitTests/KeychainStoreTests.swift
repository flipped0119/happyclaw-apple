import Foundation
@testable import HappyClawKit
import Security
import Testing

struct KeychainStoreTests {
    @Test("KeychainStore save/load/delete queries set kSecAttrSynchronizable and accessibility safely without force-unwraps")
    func keychainSynchronizableQueries() throws {
        let store = KeychainStore(service: "io.happyclaw.ios.unit-tests")
        let sampleData = Data("{\"ok\":true}".utf8)

        let syncedSave = store.makeSaveQuery(data: sampleData, synchronizable: true)
        #expect((syncedSave[kSecAttrSynchronizable as String] as? Bool) == true)
        #expect((syncedSave[kSecAttrAccessible as String] as? String) == (kSecAttrAccessibleAfterFirstUnlock as String))
        #expect((syncedSave[kSecAttrService as String] as? String) == "io.happyclaw.ios.unit-tests")
        #expect((syncedSave[kSecValueData as String] as? Data) == sampleData)
        // Verify CFDictionary bridging produces real CFBoolean values (kCFBooleanTrue / kCFBooleanFalse) for Security.framework.
        let syncedCF = syncedSave as CFDictionary
        let syncedPtr = try #require(CFDictionaryGetValue(syncedCF, Unmanaged.passUnretained(kSecAttrSynchronizable).toOpaque()))
        let syncedRef = Unmanaged<AnyObject>.fromOpaque(syncedPtr).takeUnretainedValue()
        #expect(CFGetTypeID(syncedRef) == CFBooleanGetTypeID())
        #expect(CFEqual(syncedRef, kCFBooleanTrue))

        let localSave = store.makeSaveQuery(data: sampleData, synchronizable: false)
        #expect((localSave[kSecAttrSynchronizable as String] as? Bool) == false)
        #expect((localSave[kSecAttrAccessible as String] as? String) == (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String))
        let localCF = localSave as CFDictionary
        let localPtr = try #require(CFDictionaryGetValue(localCF, Unmanaged.passUnretained(kSecAttrSynchronizable).toOpaque()))
        let localRef = Unmanaged<AnyObject>.fromOpaque(localPtr).takeUnretainedValue()
        #expect(CFGetTypeID(localRef) == CFBooleanGetTypeID())
        #expect(CFEqual(localRef, kCFBooleanFalse))

        let syncedLoad = store.makeLoadQuery(synchronizable: true)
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
        let shared = KeychainStore(service: "io.happyclaw.shared.unit-tests", accessGroup: "TEAM.io.happyclaw.ios.shared")
        let data = Data("{}".utf8)
        for query in [shared.makeSaveQuery(data: data, synchronizable: false), shared.makeLoadQuery(synchronizable: false), shared.makeDeleteQuery()] {
            #expect((query[kSecAttrAccessGroup as String] as? String) == "TEAM.io.happyclaw.ios.shared")
        }
        let primary = KeychainStore(service: "io.happyclaw.ios.unit-tests")
        for query in [primary.makeSaveQuery(data: data, synchronizable: true), primary.makeLoadQuery(synchronizable: true), primary.makeDeleteQuery()] {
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
}
