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
    func readAnchorsAreNamespacedPerIdentity() async throws {
        let defaults = UserDefaults(suiteName: "p2-anchor-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let key = "web:w#agent:a"
        var store = makeStore(defaults)
        store.activateIdentity(serverURL: "https://a.example", username: "alice")
        store.rememberReadAnchor("m-alice", for: key)

        // Same server, another account.
        store = try await replacing(store, reason: .switch(revokeSession: false))
        #expect(store.lastReadAnchorBySessionKey.isEmpty)
        store.activateIdentity(serverURL: "https://a.example", username: "bob")
        #expect(store.lastReadAnchorBySessionKey[key] == nil)
        store.rememberReadAnchor("m-bob", for: key)

        // Same account name on another server.
        store = try await replacing(store, reason: .switch(revokeSession: false))
        store.activateIdentity(serverURL: "https://b.example", username: "alice")
        #expect(store.lastReadAnchorBySessionKey[key] == nil)

        // Back to the first identity: its own position, also after a cold start.
        store = try await replacing(store, reason: .switch(revokeSession: false))
        store.activateIdentity(serverURL: "https://a.example", username: "alice")
        #expect(store.lastReadAnchorBySessionKey[key]?.messageId == "m-alice")
        var relaunched = makeStore(defaults)
        relaunched.activateIdentity(serverURL: "https://a.example", username: "bob")
        #expect(relaunched.lastReadAnchorBySessionKey[key]?.messageId == "m-bob")

        // Signing out deletes only the signed-out identity's positions.
        relaunched = try await replacing(relaunched, reason: .signOut(clearOutbox: false))
        relaunched.activateIdentity(serverURL: "https://a.example", username: "bob")
        #expect(relaunched.lastReadAnchorBySessionKey[key] == nil)
        relaunched = try await replacing(relaunched, reason: .switch(revokeSession: false))
        relaunched.activateIdentity(serverURL: "https://a.example", username: "alice")
        #expect(relaunched.lastReadAnchorBySessionKey[key]?.messageId == "m-alice")
    }

    /// Ends the store's session and returns the owner of the replacement session.
    private func replacing(_ store: AppStore, reason: AccountSession.EndReason) async throws -> AppStore {
        let ended = store.session
        let next = try #require(store.environment.replaceSession(ending: ended, reason: reason))
        await ended.end(reason: reason).value
        return next
    }

    @Test("The pre-namespacing global anchor store is discarded, not handed to the next identity")
    func legacyGlobalAnchorsAreDiscarded() throws {
        let defaults = UserDefaults(suiteName: "p2-anchor-legacy-\(UUID())")!
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        let legacy = ["web:w#agent:a": StoredReadAnchor(messageId: "m-old", updatedAt: Date(timeIntervalSince1970: 1))]
        defaults.set(try JSONEncoder().encode(legacy), forKey: AppStore.lastReadAnchorsDefaultsKey)

        let store = makeStore(defaults)
        #expect(defaults.object(forKey: AppStore.lastReadAnchorsDefaultsKey) == nil)
        store.activateIdentity(serverURL: "https://a.example", username: "alice")
        #expect(store.lastReadAnchorBySessionKey.isEmpty)
    }

    // Regression: the server stores runAt as `toISOString()` (with milliseconds), which the
    // editor failed to parse and silently replaced with "an hour from now".
    @Test("Run times with or without fractional seconds parse to the same instant")
    func runAtParsesServerFormat() throws {
        let fractional = try #require(AutomationEditorView.parseRunAt("2026-12-08T01:30:00.000Z"))
        let plain = try #require(AutomationEditorView.parseRunAt("2026-12-08T01:30:00Z"))
        #expect(fractional == plain)
        #expect(fractional == Date(timeIntervalSince1970: 1_796_693_400))
        let millis = try #require(AutomationEditorView.parseRunAt("2026-12-08T01:30:00.250Z"))
        #expect(millis.timeIntervalSince(plain) == 0.25)
        #expect(AutomationEditorView.parseRunAt("tomorrow") == nil)
        #expect(AutomationEditorView.parseRunAt("") == nil)
        #expect(AutomationEditorView.parseRunAt(nil) == nil)
    }

    @Test("An unparseable run time survives an untouched save; a parsed or edited one round-trips")
    func runAtWriteBackKeepsUnknownValues() throws {
        #expect(AutomationRunAtValue.unparsedOriginal("2026-12-08T01:30:00.000Z") == nil)
        #expect(AutomationRunAtValue.unparsedOriginal(nil) == nil)
        #expect(AutomationRunAtValue.unparsedOriginal("") == nil)
        #expect(AutomationRunAtValue.unparsedOriginal("next tuesday") == "next tuesday")

        let picked = Date(timeIntervalSince1970: 1_796_693_400)
        // Untouched: the original text goes back unchanged instead of a guessed time.
        #expect(AutomationRunAtValue.serialize(picked, unparsedOriginal: "next tuesday", untouched: true) == "next tuesday")
        // Edited: the picked time is written in the server's own format.
        let edited = AutomationRunAtValue.serialize(picked, unparsedOriginal: "next tuesday", untouched: false)
        #expect(edited == "2026-12-08T01:30:00.000Z")
        #expect(AutomationRunAtValue.serialize(picked, unparsedOriginal: nil, untouched: true) == edited)
        #expect(AutomationEditorView.parseRunAt(edited) == picked)
    }
}
