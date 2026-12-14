import Foundation
import Testing
import HappyClawCore
import HappyClawKit
@testable import HappyClawFeatures

private final class AnchorCredentials: CredentialStoring, @unchecked Sendable {
    func save(_ credentials: ServerCredentials) throws {}
    func load() -> ServerCredentials? { nil }
    func clear() {}
}

@Suite("Per-identity read anchors and automation run times")
@MainActor
struct P2AnchorsAndRunAtTests {
    private func makeStore(_ defaults: UserDefaults) -> AppStore {
        AppStore(
            keychain: AnchorCredentials(), userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: URLSession(configuration: .ephemeral),
            stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("p2-anchor-\(UUID())"),
            autoRestore: false, enableWebSocket: false
        )
    }

    // Regression: anchors lived under one global key, so the same session key on another
    // server or account restored a position the user never read.
    @Test("Read anchors are kept per server and account")
    func readAnchorsAreNamespacedPerIdentity() async {
        let defaults = TestDefaults.suite(named: "p2-anchor-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let key = "web:w#agent:a"
        let store = makeStore(defaults)

        store.activateIdentity(serverURL: "https://a.example", username: "alice")
        store.rememberReadAnchor("m-alice", for: key)

        // Same server, another account.
        await store.closeAccountSession(reason: .switchAccount).value
        #expect(store.lastReadAnchorBySessionKey.isEmpty)
        store.activateIdentity(serverURL: "https://a.example", username: "bob")
        #expect(store.lastReadAnchorBySessionKey[key] == nil)
        store.rememberReadAnchor("m-bob", for: key)

        // Same account name on another server.
        await store.closeAccountSession(reason: .switchAccount).value
        store.activateIdentity(serverURL: "https://b.example", username: "alice")
        #expect(store.lastReadAnchorBySessionKey[key] == nil)

        // Back to the first identity: its own position, also after a cold start.
        await store.closeAccountSession(reason: .switchAccount).value
        store.activateIdentity(serverURL: "https://a.example", username: "alice")
        #expect(store.lastReadAnchorBySessionKey[key]?.messageId == "m-alice")
        let relaunched = makeStore(defaults)
        relaunched.activateIdentity(serverURL: "https://a.example", username: "bob")
        #expect(relaunched.lastReadAnchorBySessionKey[key]?.messageId == "m-bob")

        // Signing out deletes only the signed-out identity's positions.
        await relaunched.closeAccountSession(reason: .signOut()).value
        relaunched.activateIdentity(serverURL: "https://a.example", username: "bob")
        #expect(relaunched.lastReadAnchorBySessionKey[key] == nil)
        await relaunched.closeAccountSession(reason: .switchAccount).value
        relaunched.activateIdentity(serverURL: "https://a.example", username: "alice")
        #expect(relaunched.lastReadAnchorBySessionKey[key]?.messageId == "m-alice")
    }

    @Test("The pre-namespacing global anchor store is discarded, not handed to the next identity")
    func legacyGlobalAnchorsAreDiscarded() throws {
        let defaults = TestDefaults.suite(named: "p2-anchor-legacy-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let legacy = ["web:w#agent:a": StoredReadAnchor(messageId: "m-old", updatedAt: Date(timeIntervalSince1970: 1))]
        defaults.set(try JSONEncoder().encode(legacy), forKey: AppStore.lastReadAnchorsDefaultsKey)

        let store = makeStore(defaults)
        #expect(defaults.object(forKey: AppStore.lastReadAnchorsDefaultsKey) == nil)
        store.activateIdentity(serverURL: "https://a.example", username: "alice")
        #expect(store.lastReadAnchorBySessionKey.isEmpty)
    }

}
