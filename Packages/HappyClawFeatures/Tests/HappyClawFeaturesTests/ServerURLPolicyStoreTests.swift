import Foundation
import HappyClawCore
@testable import HappyClawFeatures
import HappyClawKit
import Testing

private final class PolicyTestCredentialStore: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var stored: ServerCredentials?
    private var clearCount = 0

    init(_ initial: ServerCredentials? = nil) {
        self.stored = initial
    }

    func save(_ credentials: ServerCredentials) throws {
        lock.withLock { stored = credentials }
    }

    func load() -> ServerCredentials? {
        lock.withLock { stored }
    }

    func clear() {
        lock.withLock {
            stored = nil
            clearCount += 1
        }
    }

    func currentClearCount() -> Int {
        lock.withLock { clearCount }
    }
}

private final class PolicyGuardURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var _requestCount = 0
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))?

    static func reset() {
        lock.withLock {
            _requestCount = 0
            handler = nil
        }
    }

    static var requestCount: Int {
        lock.withLock { _requestCount }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let currentHandler = Self.lock.withLock { () -> (@Sendable (URLRequest) throws -> (HTTPURLResponse, Data))? in
            Self._requestCount += 1
            return Self.handler
        }
        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        do {
            let (response, data) = try currentHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@MainActor
@Suite("AppStore ATS Policy & Saved Plaintext Migration (RFC-0001 #115 R0-5.6)", .serialized)
struct ServerURLPolicyStoreTests {
    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PolicyGuardURLProtocol.self]
        return URLSession(configuration: config)
    }

    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suiteName = "io.happyclaw.policy-tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    @Test("signIn, probeServerConnection, and redeemPairingLink hard-block public plaintext HTTP without issuing network calls")
    func hardBlocksPublicPlaintextAcrossAuthEntryPoints() async throws {
        PolicyGuardURLProtocol.reset()
        defer { PolicyGuardURLProtocol.reset() }

        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            keychain: PolicyTestCredentialStore(),
            userDefaults: defaults,
            urlSession: makeSession(),
            autoRestore: false,
            enableWebSocket: false
        )

        for blockedURL in ["http://claw.example.com:3000", "http://nas.lan:3000", "http://box.home.arpa:8080"] {
            await store.signIn(serverURL: blockedURL, username: "alice", password: "secret")
            #expect(store.connectionState == .signedOut)
            #expect(store.authError == ServerURLPolicy.publicPlaintextBlockedMessage)
            #expect(PolicyGuardURLProtocol.requestCount == 0)

            let probe = await store.probeServerConnection(serverURL: blockedURL)
            #expect(!probe.reachable)
            #expect(probe.errorMessage == ServerURLPolicy.publicPlaintextBlockedMessage)
            #expect(PolicyGuardURLProtocol.requestCount == 0)

            let pairURL = try #require(URL(string: blockedURL))
            await store.redeemPairingLink(HCPairingLink(serverURL: pairURL, code: "PAIR-1234"))
            #expect(store.connectionState == .signedOut)
            #expect(store.authError == ServerURLPolicy.publicPlaintextBlockedMessage)
            #expect(PolicyGuardURLProtocol.requestCount == 0)
        }
    }

    @Test("restoreSavedSessionNow surfaces actionable migration guidance for legacy plaintext Keychain URLs without clearing Keychain")
    func savedPlaintextMigrationPreservesKeychainAndGuidesUser() async throws {
        PolicyGuardURLProtocol.reset()
        defer { PolicyGuardURLProtocol.reset() }

        for legacyURL in ["http://nas.lan:3000/", "http://claw.example.com:3000"] {
            let (defaults, suite) = try makeIsolatedDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }

            let saved = ServerCredentials(serverURL: legacyURL, username: "alice", sessionToken: "tok.legacy")
            let keychain = PolicyTestCredentialStore(saved)
            let store = AppStore(
                keychain: keychain,
                userDefaults: defaults,
                urlSession: makeSession(),
                autoRestore: false,
                enableWebSocket: false
            )

            await store.restoreSavedSessionNow()

            #expect(store.connectionState == .signedOut)
            #expect(store.serverURLString == ServerURLPolicy.normalize(legacyURL))
            #expect(store.loginUsername == "alice")
            #expect(store.authError == ServerURLPolicy.savedPlaintextMigrationMessage)
            #expect(keychain.currentClearCount() == 0)
            #expect(keychain.load() == saved)
            #expect(PolicyGuardURLProtocol.requestCount == 0)
        }
    }

    @Test("restoreSavedSessionNow allows saved Tailscale MagicDNS and single-label local HTTP URLs to proceed")
    func savedTailscaleAndSingleLabelURLsRestoreNormally() async throws {
        PolicyGuardURLProtocol.reset()
        defer { PolicyGuardURLProtocol.reset() }

        for allowedURL in ["http://my-mac.tail1234.ts.net:3000", "http://mac:3000"] {
            PolicyGuardURLProtocol.reset()
            PolicyGuardURLProtocol.handler = { _ in throw URLError(.cannotConnectToHost) }

            let (defaults, suite) = try makeIsolatedDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }

            let saved = ServerCredentials(serverURL: allowedURL, username: "alice", sessionToken: "tok.allowed")
            let keychain = PolicyTestCredentialStore(saved)
            let store = AppStore(
                keychain: keychain,
                userDefaults: defaults,
                urlSession: makeSession(),
                autoRestore: false,
                enableWebSocket: false
            )

            await store.restoreSavedSessionNow()

            #expect(store.authError != ServerURLPolicy.savedPlaintextMigrationMessage)
            #expect(PolicyGuardURLProtocol.requestCount > 0)
        }
    }
}
