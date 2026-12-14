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

private final class PolicyGuardTransport: HTTPTransport, @unchecked Sendable {
    typealias RequestHandler = @Sendable (URLRequest) throws -> (HTTPURLResponse, Data)

    private let lock = NSLock()
    private var _recordedURLs: [URL] = []
    private var _handler: RequestHandler?

    var handler: RequestHandler? {
        get { lock.withLock { _handler } }
        set { lock.withLock { _handler = newValue } }
    }

    func reset() {
        lock.withLock {
            _recordedURLs = []
            _handler = nil
        }
    }

    var recordedURLs: [URL] {
        lock.withLock { _recordedURLs }
    }

    var requestCount: Int {
        lock.withLock { _recordedURLs.count }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let currentHandler = lock.withLock { () -> RequestHandler? in
            if let url = request.url {
                _recordedURLs.append(url)
            }
            return _handler
        }
        guard let currentHandler else {
            throw URLError(.cannotConnectToHost)
        }
        let (response, data) = try currentHandler(request)
        return (data, response)
    }
}

@MainActor
@Suite("AppStore ATS Policy & Saved Plaintext Migration (RFC-0001 #115 R0-5.6)")
struct ServerURLPolicyStoreTests {
    private let transport = PolicyGuardTransport()

    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suiteName = "io.happyclaw.policy-tests.\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        return (defaults, suiteName)
    }

    private func installPasskeyBridgeMockHandler() {
        transport.handler = { request in
            guard let url = request.url else {
                throw URLError(.badURL)
            }
            let path = url.path
            guard let jsonResponse = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"]),
                  let htmlResponse = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html"]) else {
                throw URLError(.badServerResponse)
            }
            if path.hasSuffix("/api/auth/passkey/login/options") {
                return (jsonResponse, Data(#"{"challenge":"dGVzdGNoYWxsZW5nZQ"}"#.utf8))
            }
            if path.hasSuffix("/api/auth/status") {
                return (jsonResponse, Data(#"{"initialized":true}"#.utf8))
            }
            if path.hasSuffix("/api/auth/passkey/apple-bridge") {
                return (htmlResponse, Data("<html>happyclaw://pair</html>".utf8))
            }
            throw URLError(.cannotConnectToHost)
        }
    }

    @Test("signIn, probeServerConnection, and redeemPairingLink hard-block public plaintext HTTP without issuing network calls")
    func hardBlocksPublicPlaintextAcrossAuthEntryPoints() async throws {
        transport.reset()
        defer { transport.reset() }

        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            keychain: PolicyTestCredentialStore(),
            userDefaults: defaults,
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )

        for blockedURL in ["http://claw.example.com:3000", "http://nas.lan:3000", "http://box.home.arpa:8080", "http://1.1.1.1:3000"] {
            await store.signIn(serverURL: blockedURL, username: "alice", password: "secret")
            #expect(store.connectionState == .signedOut)
            #expect(store.authError == ServerURLPolicy.publicPlaintextBlockedMessage)
            #expect(transport.requestCount == 0)

            let probe = await store.probeServerConnection(serverURL: blockedURL)
            #expect(!probe.reachable)
            #expect(probe.errorMessage == ServerURLPolicy.publicPlaintextBlockedMessage)
            #expect(transport.requestCount == 0)

            let pairURL = try #require(URL(string: blockedURL))
            await store.redeemPairingLink(HCPairingLink(serverURL: pairURL, code: "PAIR-1234"))
            #expect(store.connectionState == .signedOut)
            #expect(store.authError == ServerURLPolicy.publicPlaintextBlockedMessage)
            #expect(transport.requestCount == 0)
        }
    }

    @Test("resolveAllowedServerURL reports unified authError and toast for ATS-blocked and invalid URLs")
    func resolveAllowedServerURLReportsUnifiedFailures() throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            keychain: PolicyTestCredentialStore(),
            userDefaults: defaults,
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )

        let blocked = store.resolveAllowedServerURL("http://claw.example.com:3000", toastPrefix: "配对失败")
        #expect(blocked == nil)
        #expect(store.authError == ServerURLPolicy.publicPlaintextBlockedMessage)
        #expect(store.platformToast == "配对失败：不允许明文 HTTP 连接该地址")

        let invalid = store.resolveAllowedServerURL("ftp://claw.example.com", toastPrefix: "配对失败")
        #expect(invalid == nil)
        #expect(store.authError == ServerURLPolicy.invalidBaseURLMessage)
        #expect(store.platformToast == "配对失败：服务器地址无效")
    }

    @Test("signInWithPasskey web-bridge fallback enforces ServerURLPolicy gate before pairing redemption")
    func passkeyWebBridgePlaintextPairLinkBlockedByServerURLPolicy() async throws {
        transport.reset()
        defer { transport.reset() }
        installPasskeyBridgeMockHandler()

        let plaintextPairURL = try #require(URL(string: "http://claw.example.com:3000"))
        let coordinator = PasskeyAuthCoordinator(
            nativePasskeyOverride: { _, _ in
                throw PasskeyAuthError.domainNotAssociated(host: "claw.example.com")
            },
            webSessionOverride: { _ in
                HCPairingLink(serverURL: plaintextPairURL, code: "plaintext_bridge_code_12345")
            }
        )

        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            keychain: PolicyTestCredentialStore(),
            userDefaults: defaults,
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )

        await store.signInWithPasskey(serverURL: "https://claw.example.com", coordinator: coordinator)

        #expect(transport.recordedURLs.contains { $0.path.hasSuffix("/api/auth/passkey/apple-bridge") })
        #expect(store.connectionState == .signedOut)
        #expect(store.authError == ServerURLPolicy.publicPlaintextBlockedMessage)
        #expect(store.platformToast == "配对失败：不允许明文 HTTP 连接该地址")
        #expect(!transport.recordedURLs.contains { $0.path.contains("/api/auth/pair-codes/redeem") || $0.path.contains("/redeem") })
        #expect(!transport.recordedURLs.contains { $0.scheme?.lowercased() == "http" })
    }

    @Test("signInWithPasskey coordinator origin-binding also rejects downgraded http:// callback URLs")
    func passkeyWebBridgeOriginMismatchRejectedBeforeRedeem() async throws {
        @MainActor
        final class ImmediateCallbackWebSession: WebAuthSessionControlling {
            let callbackURL: URL
            let completion: @Sendable (URL?, (any Error)?) -> Void

            init(callbackURL: URL, completion: @escaping @Sendable (URL?, (any Error)?) -> Void) {
                self.callbackURL = callbackURL
                self.completion = completion
            }

            func start() -> Bool {
                let url = callbackURL
                let done = completion
                Task { @MainActor in
                    done(url, nil)
                }
                return true
            }

            func cancel() {}
        }

        transport.reset()
        defer { transport.reset() }
        installPasskeyBridgeMockHandler()

        let downgradedCallback = try #require(URL(string: "happyclaw://pair?server=http%3A%2F%2Fclaw.example.com%3A3000&code=downgraded_bridge_code_12345"))
        #expect(HCPairingLink.parse(downgradedCallback) != nil)
        let coordinator = PasskeyAuthCoordinator(
            nativePasskeyOverride: { _, _ in
                throw PasskeyAuthError.domainNotAssociated(host: "claw.example.com")
            },
            webAuthSessionFactory: { _, _, completion in
                ImmediateCallbackWebSession(callbackURL: downgradedCallback, completion: completion)
            }
        )

        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = AppStore(
            keychain: PolicyTestCredentialStore(),
            userDefaults: defaults,
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )

        await store.signInWithPasskey(serverURL: "https://claw.example.com", coordinator: coordinator)

        let expectedError = PasskeyAuthError.authorizationFailed("通行密钥回调的服务器来源与当前目标地址不匹配").errorDescription
        #expect(transport.recordedURLs.contains { $0.path.hasSuffix("/api/auth/passkey/apple-bridge") })
        #expect(store.connectionState == .signedOut)
        #expect(store.authError == expectedError)
        #expect(!transport.recordedURLs.contains { $0.path.contains("/api/auth/pair-codes/redeem") || $0.path.contains("/redeem") })
        #expect(!transport.recordedURLs.contains { $0.scheme?.lowercased() == "http" })
    }

    @Test("restoreSavedSessionNow surfaces actionable migration guidance for legacy plaintext Keychain URLs without clearing Keychain")
    func savedPlaintextMigrationPreservesKeychainAndGuidesUser() async throws {
        transport.reset()
        defer { transport.reset() }

        for legacyURL in ["http://nas.lan:3000/", "http://claw.example.com:3000"] {
            let (defaults, suite) = try makeIsolatedDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }

            let saved = ServerCredentials(serverURL: legacyURL, username: "alice", sessionToken: "tok.legacy")
            let keychain = PolicyTestCredentialStore(saved)
            let store = AppStore(
                keychain: keychain,
                userDefaults: defaults,
                httpTransport: transport,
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
            #expect(transport.requestCount == 0)
        }
    }

    @Test("restoreSavedSessionNow settles malformed Keychain URLs to signedOut with invalidBaseURLMessage without clearing Keychain")
    func savedInvalidURLRestoresCleanlyToSignedOut() async throws {
        transport.reset()
        defer { transport.reset() }

        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let saved = ServerCredentials(serverURL: "ftp://claw.example.com", username: "alice", sessionToken: "tok.bad")
        let keychain = PolicyTestCredentialStore(saved)
        let store = AppStore(
            keychain: keychain,
            userDefaults: defaults,
            httpTransport: transport,
            autoRestore: false,
            enableWebSocket: false
        )

        await store.restoreSavedSessionNow()

        #expect(store.connectionState == .signedOut)
        #expect(store.serverURLString == "ftp://claw.example.com")
        #expect(store.loginUsername == "alice")
        #expect(store.authError == ServerURLPolicy.invalidBaseURLMessage)
        #expect(keychain.currentClearCount() == 0)
        #expect(keychain.load() == saved)
        #expect(transport.requestCount == 0)
    }

    @Test("restoreSavedSessionNow allows saved Tailscale MagicDNS and single-label local HTTP URLs to proceed")
    func savedTailscaleAndSingleLabelURLsRestoreNormally() async throws {
        transport.reset()
        defer { transport.reset() }

        let cases: [(url: String, expectedHost: String)] = [
            ("http://my-mac.tail1234.ts.net:3000", "my-mac.tail1234.ts.net"),
            ("http://mac:3000", "mac"),
            ("node.tailnet.ts.net:3000", "node.tailnet.ts.net"),
            ("http://alice:secret@node.tailnet.ts.net:3000/", "node.tailnet.ts.net"),
        ]

        for entry in cases {
            transport.reset()
            transport.handler = { _ in throw URLError(.cannotConnectToHost) }

            let (defaults, suite) = try makeIsolatedDefaults()
            defer { defaults.removePersistentDomain(forName: suite) }

            let saved = ServerCredentials(serverURL: entry.url, username: "alice", sessionToken: "tok.allowed")
            let keychain = PolicyTestCredentialStore(saved)
            let store = AppStore(
                keychain: keychain,
                userDefaults: defaults,
                httpTransport: transport,
                autoRestore: false,
                enableWebSocket: false
            )

            await store.restoreSavedSessionNow()

            #expect(store.authError != ServerURLPolicy.savedPlaintextMigrationMessage)
            #expect(transport.requestCount > 0)
            #expect(transport.recordedURLs.contains { $0.host == entry.expectedHost })
            #expect(transport.recordedURLs.allSatisfy { $0.user == nil && $0.password == nil })
        }
    }
}
