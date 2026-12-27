import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import Security
import Testing
@testable import HappyClawFeatures
import HappyClawFeatureSupport

/// RFC-0001 R0-6.4 / R0-6.5 (#98): a cold start reads the credentials once, and an unreadable
/// Keychain keeps restoring instead of signing out.
@MainActor
@Suite("Cold-start credential read (#98)")
struct ColdStartCredentialTests {
    private final class CountingCredentials: CredentialStoring, @unchecked Sendable {
        private let lock = NSLock()
        private var _reads = 0
        private var _result: CredentialReadResult
        init(_ result: CredentialReadResult) { _result = result }

        var reads: Int { lock.withLock { _reads } }
        func set(_ result: CredentialReadResult) { lock.withLock { _result = result } }

        func readCredentials(authenticationContext: AnyObject?) -> CredentialReadResult {
            lock.withLock { _reads += 1; return _result }
        }
        func load(authenticationContext: AnyObject?) -> ServerCredentials? {
            readCredentials(authenticationContext: authenticationContext).credentials
        }
        func load() -> ServerCredentials? { load(authenticationContext: nil) }
        func loadUnprotected() -> ServerCredentials? { load(authenticationContext: nil) }
        func save(_ credentials: ServerCredentials) throws {}
        func clear() {}
    }

    private func makeEnvironment(_ keychain: CountingCredentials, suite: String) throws -> AppEnvironment {
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        defaults.set(true, forKey: HCRetiredVoiceEngineCleanup.completedDefaultsKey)
        let transport = StubHTTPTransport { _ in throw URLError(.notConnectedToInternet) }
        return AppEnvironment(
            keychain: keychain,
            userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(), httpTransport: transport,
            stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true),
            autoRestore: false, enableWebSocket: false,
            registerAsActive: false, wireSystemServices: false
        )
    }

    private let saved = ServerCredentials(serverURL: "https://claw.example.com", username: "alice", sessionToken: "fixture")

    @Test("6.4: a cold-start restore reads the credentials exactly once")
    func coldStartReadsOnce() async throws {
        let keychain = CountingCredentials(.found(saved))
        let env = try makeEnvironment(keychain, suite: "hc-cold-read-\(UUID().uuidString)")
        #expect(keychain.reads == 0)
        let restore = try #require(env.restoreSavedAccountSession())
        await restore.value
        #expect(keychain.reads == 1)
        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("6.5: an unreadable Keychain keeps restoring and retries when data becomes available")
    func unavailableKeychainDefersRestore() async throws {
        let keychain = CountingCredentials(.unavailable(errSecInteractionNotAllowed))
        let env = try makeEnvironment(keychain, suite: "hc-cold-unavail-\(UUID().uuidString)")
        #expect(env.restoreSavedAccountSession() == nil)
        #expect(env.currentSession == nil)
        #expect(env.awaitingProtectedData)
        #expect(env.signedOutStore.connectionState == .authenticating)

        keychain.set(.found(saved))
        let retry = try #require(env.protectedDataDidBecomeAvailable())
        #expect(env.awaitingProtectedData == false)
        #expect(env.currentSession?.state == .restoring)
        await retry.value
        #expect(keychain.reads == 2)
        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("6.5: an absent credential after the retry signs out instead of spinning")
    func absentAfterRetrySignsOut() throws {
        let keychain = CountingCredentials(.unavailable(errSecInteractionNotAllowed))
        let env = try makeEnvironment(keychain, suite: "hc-cold-absent-\(UUID().uuidString)")
        _ = env.restoreSavedAccountSession()
        keychain.set(.absent)
        #expect(env.protectedDataDidBecomeAvailable() == nil)
        #expect(env.awaitingProtectedData == false)
        #expect(env.signedOutStore.connectionState == .signedOut)
    }

    @Test("6.5: without the protected-data notification, a window becoming active retries the restore")
    func sceneActivationRetriesDeferredRestore() async throws {
        let keychain = CountingCredentials(.unavailable(errSecInteractionNotAllowed))
        let env = try makeEnvironment(keychain, suite: "hc-cold-scene-\(UUID().uuidString)")
        _ = env.restoreSavedAccountSession()
        #expect(env.awaitingProtectedData)

        keychain.set(.found(saved))
        env.handleScenePhaseChange(scene: env.makeSceneSession(isMainWindow: true), phase: .active)
        #expect(env.awaitingProtectedData == false)
        #expect(env.currentSession != nil)
        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test("6.5: a Keychain that stays unreadable falls back to the login form after the retry cap")
    func retryCapFallsBackToSignedOut() throws {
        let keychain = CountingCredentials(.unavailable(errSecInteractionNotAllowed))
        let env = try makeEnvironment(keychain, suite: "hc-cold-cap-\(UUID().uuidString)")
        _ = env.restoreSavedAccountSession()
        for _ in 0..<(AppEnvironment.maxProtectedDataRetries - 1) {
            _ = env.protectedDataDidBecomeAvailable()
            #expect(env.awaitingProtectedData)
            #expect(env.signedOutStore.connectionState == .authenticating)
        }
        _ = env.protectedDataDidBecomeAvailable()
        #expect(env.awaitingProtectedData == false)
        #expect(env.signedOutStore.connectionState == .signedOut)
    }
}
