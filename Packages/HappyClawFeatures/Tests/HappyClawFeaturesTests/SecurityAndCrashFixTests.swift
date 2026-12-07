import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures

private final class SecurityFixCredentials: CredentialStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var credentials: ServerCredentials?

    func save(_ credentials: ServerCredentials) throws {
        lock.withLock { self.credentials = credentials }
    }

    func load() -> ServerCredentials? {
        lock.withLock { credentials }
    }

    func clear() {
        lock.withLock { credentials = nil }
    }
}

private final class SecurityFixURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: (@Sendable (URLRequest) async -> (Int, String))?
    private var loadingTask: Task<Void, Never>?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        loadingTask = Task { @Sendable [self, request = request] in
            let (status, body) = await SecurityFixURLProtocol.handler?(request) ?? (200, "{}")
            guard let url = request.url,
                  let response = HTTPURLResponse(
                      url: url,
                      statusCode: status,
                      httpVersion: "HTTP/1.1",
                      headerFields: ["Content-Type": "application/json"]
                  ) else {
                client?.urlProtocol(self, didFailWithError: URLError(.badURL))
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {
        loadingTask?.cancel()
    }
}

private actor SecurityFixRequestRecorder {
    private(set) var paths: [String] = []

    func record(_ request: URLRequest) {
        if let path = request.url?.path {
            paths.append(path)
        }
    }
}

@MainActor
private final class SecurityFixWebSession: WebAuthSessionControlling {
    private let callbackURL: URL?
    private let error: (any Error)?
    private let completion: @Sendable (URL?, (any Error)?) -> Void
    var cancelCount = 0

    init(
        callbackURL: URL?,
        error: (any Error)? = nil,
        completion: @escaping @Sendable (URL?, (any Error)?) -> Void
    ) {
        self.callbackURL = callbackURL
        self.error = error
        self.completion = completion
    }

    func start() -> Bool {
        completion(callbackURL, error)
        return true
    }

    func cancel() {
        cancelCount += 1
    }
}

@Suite("Security, entitlements, and crash-safety regressions", .serialized)
@MainActor
struct SecurityAndCrashFixTests {
    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suite = "hc-security-fix-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        return (defaults, suite)
    }

    private func makeStore(defaults: UserDefaults) -> AppStore {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SecurityFixURLProtocol.self]
        return AppStore(
            keychain: SecurityFixCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            urlSession: URLSession(configuration: config),
            stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("hc-sec-\(UUID().uuidString)"),
            autoRestore: false,
            enableWebSocket: false
        )
    }

    private func expectAuthorizationFailed(_ result: Result<HCPairingLink, any Error>, sourceLocation: SourceLocation = #_sourceLocation) {
        switch result {
        case .success(let link):
            Issue.record("Expected authorizationFailed, got success for \(link.serverURL.absoluteString)", sourceLocation: sourceLocation)
        case .failure(let error):
            guard let passkeyError = error as? PasskeyAuthError, case .authorizationFailed = passkeyError else {
                Issue.record("Expected PasskeyAuthError.authorizationFailed, got \(error)", sourceLocation: sourceLocation)
                return
            }
        }
    }

    @Test("Passkey web-bridge callback enforces HTTPS and exact origin + base path match")
    func passkeyWebBridgeCallbackOriginAndHTTPSValidation() async throws {
        let expectedRoot = try #require(URL(string: "https://claw.example.com"))
        let expectedSubpath = try #require(URL(string: "https://claw.example.com/team/"))
        let expectedCustomPort = try #require(URL(string: "https://claw.example.com:8443"))

        // 1. Matching HTTPS origin succeeds
        let matchingURL = try #require(URL(string: "happyclaw://pair?server=https%3A%2F%2Fclaw.example.com&code=valid_code_1234567890"))
        let matchingResult = PasskeyAuthCoordinator.mapWebAuthCallback(
            callbackURL: matchingURL,
            error: nil,
            expectedServerURL: expectedRoot
        )
        let matchingLink = try matchingResult.get()
        #expect(matchingLink.code == "valid_code_1234567890")
        #expect(matchingLink.serverURL.host?.lowercased() == "claw.example.com")

        // 2. Case-insensitive host, explicit default port 443, and trailing slash succeed
        let normalizedURL = try #require(URL(string: "happyclaw://pair?server=https%3A%2F%2FCLAW.EXAMPLE.COM%3A443%2F&code=valid_code_2234567890"))
        let normalizedLink = try PasskeyAuthCoordinator.mapWebAuthCallback(
            callbackURL: normalizedURL,
            error: nil,
            expectedServerURL: expectedRoot
        ).get()
        #expect(normalizedLink.code == "valid_code_2234567890")

        // 3. Matching normalized base path succeeds regardless of trailing slash
        let matchingSubpathURL = try #require(URL(string: "happyclaw://pair?server=https%3A%2F%2Fclaw.example.com%2Fteam&code=valid_code_3234567890"))
        let matchingSubpathLink = try PasskeyAuthCoordinator.mapWebAuthCallback(
            callbackURL: matchingSubpathURL,
            error: nil,
            expectedServerURL: expectedSubpath
        ).get()
        #expect(matchingSubpathLink.code == "valid_code_3234567890")

        // 4. HTTP downgrade is rejected
        let httpDowngradeURL = try #require(URL(string: "happyclaw://pair?server=http%3A%2F%2Fclaw.example.com&code=downgrade_code_123456"))
        expectAuthorizationFailed(
            PasskeyAuthCoordinator.mapWebAuthCallback(
                callbackURL: httpDowngradeURL,
                error: nil,
                expectedServerURL: expectedRoot
            )
        )

        // 5. Foreign host is rejected
        let foreignHostURL = try #require(URL(string: "happyclaw://pair?server=https%3A%2F%2Fevil.example.com&code=foreign_host_12345678"))
        expectAuthorizationFailed(
            PasskeyAuthCoordinator.mapWebAuthCallback(
                callbackURL: foreignHostURL,
                error: nil,
                expectedServerURL: expectedRoot
            )
        )

        // 6. Port mismatch (both explicit vs default and default vs explicit) is rejected
        let wrongPortURL = try #require(URL(string: "happyclaw://pair?server=https%3A%2F%2Fclaw.example.com%3A8443&code=wrong_port_1234567890"))
        expectAuthorizationFailed(
            PasskeyAuthCoordinator.mapWebAuthCallback(
                callbackURL: wrongPortURL,
                error: nil,
                expectedServerURL: expectedRoot
            )
        )
        expectAuthorizationFailed(
            PasskeyAuthCoordinator.mapWebAuthCallback(
                callbackURL: matchingURL,
                error: nil,
                expectedServerURL: expectedCustomPort
            )
        )

        // 7. Base path mismatch is rejected
        let wrongPathURL = try #require(URL(string: "happyclaw://pair?server=https%3A%2F%2Fclaw.example.com%2Fother&code=wrong_path_1234567890"))
        expectAuthorizationFailed(
            PasskeyAuthCoordinator.mapWebAuthCallback(
                callbackURL: wrongPathURL,
                error: nil,
                expectedServerURL: expectedSubpath
            )
        )
        expectAuthorizationFailed(
            PasskeyAuthCoordinator.mapWebAuthCallback(
                callbackURL: matchingURL,
                error: nil,
                expectedServerURL: expectedSubpath
            )
        )

        // 8. End-to-end authenticateViaWebSession rejects non-HTTPS server URL and foreign callback URL
        let coordinator = PasskeyAuthCoordinator { _, _, completion in
            SecurityFixWebSession(callbackURL: foreignHostURL, completion: completion)
        }
        let httpServer = try #require(URL(string: "http://claw.example.com"))
        do {
            _ = try await coordinator.authenticateViaWebSession(serverURL: httpServer)
            Issue.record("Expected non-HTTPS server URL to fail with invalidRelyingParty")
        } catch let error as PasskeyAuthError {
            if case .invalidRelyingParty = error {
                // expected
            } else {
                Issue.record("Expected PasskeyAuthError.invalidRelyingParty, got \(error)")
            }
        }

        do {
            _ = try await coordinator.authenticateViaWebSession(serverURL: expectedRoot)
            Issue.record("Expected foreign callback host to fail with authorizationFailed")
        } catch let error as PasskeyAuthError {
            if case .authorizationFailed = error {
                // expected
            } else {
                Issue.record("Expected PasskeyAuthError.authorizationFailed, got \(error)")
            }
        }
    }

    @Test("signInWithPasskey web-bridge failure resets auth flags and restores previous connectionState")
    func passkeyWebBridgeFailureResetsAuthFlagsAndRestoresState() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defer { SecurityFixURLProtocol.handler = nil }

        let store = makeStore(defaults: defaults)
        #expect(store.connectionState == .signedOut)

        let recorder = SecurityFixRequestRecorder()
        SecurityFixURLProtocol.handler = { request in
            await recorder.record(request)
            switch request.url?.path {
            case "/api/auth/passkey/login/options":
                return (200, #"{"challenge":"YWJjZGVmZ2hpamtsbW5vcA","rpId":"bridge.example.com"}"#)
            case "/api/auth/status":
                return (200, #"{"initialized":true}"#)
            case "/api/auth/passkey/apple-bridge":
                return (200, "<html>happyclaw://pair</html>")
            case "/api/auth/pair-codes/redeem":
                return (403, #"{"error":"pair code expired"}"#)
            default:
                return (404, #"{"error":"not found"}"#)
            }
        }

        let matchingCallback = try #require(
            URL(string: "happyclaw://pair?server=https%3A%2F%2Fbridge.example.com&code=expired_bridge_code_123456")
        )
        let failingRedeemCoordinator = PasskeyAuthCoordinator(
            nativePasskeyOverride: { _, url in
                throw PasskeyAuthError.domainNotAssociated(host: url.host ?? "")
            },
            webAuthSessionFactory: { _, _, completion in
                SecurityFixWebSession(callbackURL: matchingCallback, completion: completion)
            }
        )

        // 1. Signed-out passkey login -> bridge fallback -> redeem failure must restore .signedOut and reset both flags.
        await store.signInWithPasskey(serverURL: "https://bridge.example.com", coordinator: failingRedeemCoordinator)
        #expect(store.connectionState == .signedOut)
        #expect(store.isAuthenticatingPasskey == false)
        #expect(store.isSwitchingServer == false)
        #expect(store.authError != nil)
        #expect((await recorder.paths).contains("/api/auth/pair-codes/redeem"))

        // 2. Foreign callback origin during bridge fallback must fail BEFORE redeeming and leave state clean.
        let foreignRecorder = SecurityFixRequestRecorder()
        SecurityFixURLProtocol.handler = { request in
            await foreignRecorder.record(request)
            switch request.url?.path {
            case "/api/auth/passkey/login/options":
                return (200, #"{"challenge":"YWJjZGVmZ2hpamtsbW5vcA","rpId":"bridge.example.com"}"#)
            case "/api/auth/status":
                return (200, #"{"initialized":true}"#)
            case "/api/auth/passkey/apple-bridge":
                return (200, "<html>happyclaw://pair</html>")
            default:
                return (200, "{}")
            }
        }
        let foreignCallback = try #require(
            URL(string: "happyclaw://pair?server=https%3A%2F%2Fevil.example.com&code=hijacked_bridge_code_12345")
        )
        let foreignOriginCoordinator = PasskeyAuthCoordinator(
            nativePasskeyOverride: { _, url in
                throw PasskeyAuthError.domainNotAssociated(host: url.host ?? "")
            },
            webAuthSessionFactory: { _, _, completion in
                SecurityFixWebSession(callbackURL: foreignCallback, completion: completion)
            }
        )

        await store.signInWithPasskey(serverURL: "https://bridge.example.com", coordinator: foreignOriginCoordinator)
        #expect(store.connectionState == .signedOut)
        #expect(store.isAuthenticatingPasskey == false)
        #expect(store.isSwitchingServer == false)
        #expect(store.authError != nil)
        #expect(!(await foreignRecorder.paths).contains("/api/auth/pair-codes/redeem"))
    }

    @Test("App Lock gates incoming URLs, pairing alerts, and system routes and clears pending confirmation on lock")
    func appLockGatesPairingIncomingURLAndSystemRoutes() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let lockDefaultsSuite = "hc-security-lock-\(UUID().uuidString)"
        let lockDefaults = try #require(UserDefaults(suiteName: lockDefaultsSuite))
        defer { lockDefaults.removePersistentDomain(forName: lockDefaultsSuite) }

        let appLock = AppLockCoordinator(userDefaults: lockDefaults, authenticator: { _ in .succeeded })
        let store = makeStore(defaults: defaults)
        store.enterDemoMode()
        let workspace = try #require(store.workspaces.first)

        let existingLink = try #require(
            HCPairingLink.parse("happyclaw://pair?server=https%3A%2F%2Fa.example.com&code=existing_pair_code_123456")
        )
        let lockedPairURL = try #require(
            URL(string: "happyclaw://pair?server=https%3A%2F%2Fb.example.com&code=locked_pair_code_12345678")
        )
        let lockedPairLink = try #require(HCPairingLink.parse(lockedPairURL))
        let lockedRouteURL = try #require(URL(string: "happyclaw://pending"))

        // 1. dismissTransientOverlaysForAppLock clears any visible pairing confirmation alert.
        store.presentPairingLink(existingLink, appLock: appLock)
        #expect(store.pendingPairConfirmation?.link == existingLink)
        store.dismissTransientOverlaysForAppLock()
        #expect(store.pendingPairConfirmation == nil)

        // 2. Engage App Lock.
        #expect(await appLock.setEnabled(true))
        appLock.lockIfEnabled()
        #expect(appLock.isLocked == true)

        // 3. While locked, presentPairingLink / handleIncomingURL / performSystemRoute must NOT expose alerts, sheets, or send prompts.
        store.presentPairingLink(existingLink, appLock: appLock)
        #expect(store.pendingPairConfirmation == nil)
        #expect(store.pendingLockedPairingLink == existingLink)

        store.handleIncomingURL(lockedPairURL, appLock: appLock)
        #expect(store.pendingPairConfirmation == nil)
        #expect(store.pendingLockedPairingLink == lockedPairLink)

        store.chatInboxPresented = false
        store.selectedTab = .agents
        store.handleIncomingURL(lockedRouteURL, appLock: appLock)
        #expect(store.chatInboxPresented == false)
        #expect(store.selectedTab == .agents)
        #expect(store.pendingSystemRoute == .pending)

        let filesRoute = HCSystemRoute.files(workspace: workspace.jid, path: "README.md")
        #expect(await store.performSystemRoute(filesRoute, send: false, appLock: appLock) == false)
        #expect(store.showWorkspaceFilesSheet == false)
        #expect(store.pendingSystemRoute == filesRoute)

        // Explicit send route (Siri/Shortcuts) must be rejected while locked without overwriting composer or queuing auto-send.
        store.composerText = ""
        #expect(
            await store.performSystemRoute(
                .newTask(workspace: workspace.jid, prompt: "should not send while locked", newSession: false),
                send: true,
                appLock: appLock
            ) == false
        )
        #expect(store.composerText.isEmpty)
        #expect(store.pendingSystemRoute == filesRoute)

        // consumePendingSystemRoute must also stay gated while locked.
        await store.consumePendingSystemRoute(appLock: appLock)
        #expect(store.showWorkspaceFilesSheet == false)
        #expect(store.pendingSystemRoute == filesRoute)

        // 4. Unlocking automatically drains the deferred pairing prompt and system route.
        await appLock.unlock()
        #expect(appLock.isLocked == false)
        for _ in 0 ..< 50 {
            if store.pendingPairConfirmation != nil && store.pendingSystemRoute == nil {
                break
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.pendingPairConfirmation?.link == lockedPairLink)
        #expect(store.pendingLockedPairingLink == nil)
        #expect(store.pendingSystemRoute == nil)
        #expect(store.showWorkspaceFilesSheet == true)
    }

    @Test("DEVELOPMENT_TEAM-expanded iCloud KVS and shared Keychain gates succeed when signed and fail closed when empty")
    func developmentTeamExpandedEntitlementGates() {
        // iCloud KVS: signed `$(DEVELOPMENT_TEAM).$(HAPPYCLAW_BUNDLE_ID)` passes; empty team `.io.happyclaw.ios` fails closed.
        #expect(
            UbiquitousKeyValueStoreAdapter.isEntitlementDeclared(
                in: [
                    "HappyClawICloudKVSEnabled": "YES",
                    "HappyClawICloudKVStoreIdentifier": "ABCDE12345.io.happyclaw.ios",
                ],
                bundleIdentifier: "io.happyclaw.ios"
            ) == true
        )
        #expect(
            UbiquitousKeyValueStoreAdapter.isEntitlementDeclared(
                in: [
                    "HappyClawICloudKVSEnabled": "YES",
                    "HappyClawICloudKVStoreIdentifier": ".io.happyclaw.ios",
                ],
                bundleIdentifier: "io.happyclaw.ios"
            ) == false
        )
        #expect(
            UbiquitousKeyValueStoreAdapter.isEntitlementDeclared(
                in: [
                    "HappyClawICloudKVSEnabled": "YES",
                    "HappyClawICloudKVStoreIdentifier": "$(DEVELOPMENT_TEAM).io.happyclaw.ios",
                ],
                bundleIdentifier: "io.happyclaw.ios"
            ) == false
        )

        // Shared Keychain group: signed `$(DEVELOPMENT_TEAM).$(HAPPYCLAW_BUNDLE_ID).shared` passes; empty team fails closed.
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
                in: ["HappyClawKeychainGroup": ".io.happyclaw.ios.shared"],
                bundleIdentifier: "io.happyclaw.ios"
            ) == nil
        )
        #expect(
            KeychainStore.validatedExtensionAccessGroup(
                in: ["HappyClawKeychainGroup": ".io.happyclaw.ios.shared"],
                bundleIdentifier: "io.happyclaw.ios.share"
            ) == nil
        )
        #expect(
            KeychainStore.validatedExtensionAccessGroup(
                in: ["HappyClawKeychainGroup": "$(DEVELOPMENT_TEAM).io.happyclaw.ios.shared"],
                bundleIdentifier: "io.happyclaw.ios"
            ) == nil
        )
    }

    // Regression: `AppStoreLockDeferredStorage.Entry.clearObserver()` calls the MainActor-isolated
    // `removeUnlockObserver(_:)`; without `@MainActor` on the nested class Swift 6 refused to compile
    // it. Moving the deferred drain to another App Lock coordinator must detach the old observer.
    @Test("Re-scheduling the locked pairing drain on another App Lock detaches the previous unlock observer")
    func lockedPairingDrainMovesBetweenAppLockCoordinators() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let firstSuite = "hc-security-lock-a-\(UUID().uuidString)"
        let firstDefaults = try #require(UserDefaults(suiteName: firstSuite))
        defer { firstDefaults.removePersistentDomain(forName: firstSuite) }
        let secondSuite = "hc-security-lock-b-\(UUID().uuidString)"
        let secondDefaults = try #require(UserDefaults(suiteName: secondSuite))
        defer { secondDefaults.removePersistentDomain(forName: secondSuite) }

        let firstLock = AppLockCoordinator(userDefaults: firstDefaults, authenticator: { _ in .succeeded })
        let secondLock = AppLockCoordinator(userDefaults: secondDefaults, authenticator: { _ in .succeeded })
        #expect(await firstLock.setEnabled(true))
        #expect(await secondLock.setEnabled(true))
        firstLock.lockIfEnabled()
        secondLock.lockIfEnabled()

        let store = makeStore(defaults: defaults)
        let firstLink = try #require(
            HCPairingLink.parse("happyclaw://pair?server=https%3A%2F%2Fa.example.com&code=first_pair_code_12345678")
        )
        let secondLink = try #require(
            HCPairingLink.parse("happyclaw://pair?server=https%3A%2F%2Fb.example.com&code=second_pair_code_1234567")
        )

        store.presentPairingLink(firstLink, appLock: firstLock)
        #expect(store.pendingLockedPairingLink == firstLink)
        store.presentPairingLink(secondLink, appLock: secondLock)
        #expect(store.pendingLockedPairingLink == secondLink)

        // The first coordinator no longer drives the drain: unlocking it leaves the link deferred.
        await firstLock.unlock()
        #expect(firstLock.isLocked == false)
        for _ in 0 ..< 10 {
            await Task.yield()
        }
        #expect(store.pendingPairConfirmation == nil)
        #expect(store.pendingLockedPairingLink == secondLink)

        // Unlocking the coordinator that now owns the observer presents the deferred link once.
        await secondLock.unlock()
        #expect(secondLock.isLocked == false)
        for _ in 0 ..< 50 {
            if store.pendingPairConfirmation != nil { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(store.pendingPairConfirmation?.link == secondLink)
        #expect(store.pendingLockedPairingLink == nil)
    }
}
