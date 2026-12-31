import Foundation
import HappyClawCore
import HappyClawKit
import Testing
@testable import HappyClawFeatures
import HappyClawFeatureSupport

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

private actor SecurityFixRequestRecorder {
    private(set) var paths: [String] = []

    func record(_ request: URLRequest) {
        if let path = request.url?.path {
            paths.append(path)
        }
    }
}

@Suite("Security, entitlements, and crash-safety regressions")
@MainActor
struct SecurityAndCrashFixTests {
    private let transport = StubHTTPTransport()

    private func makeIsolatedDefaults() throws -> (UserDefaults, String) {
        let suite = "hc-security-fix-\(UUID().uuidString)"
        let defaults = try #require(TestDefaults.suite(named: suite))
        defaults.removePersistentDomain(forName: suite)
        defaults.set(false, forKey: AppStore.iCloudSyncEnabledKey)
        return (defaults, suite)
    }

    private func makeStore(defaults: UserDefaults) -> AppStore {
        return AppStore(
            keychain: SecurityFixCredentials(),
            userDefaults: defaults,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: transport,
            stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("hc-sec-\(UUID().uuidString)"),
            autoRestore: false,
            enableWebSocket: false
        )
    }

    @Test("signInWithPasskey never falls back to removed apple-bridge and guides users to QR pairing on unassociated domains")
    func passkeyUnassociatedDomainDoesNotFallbackToWebBridge() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = makeStore(defaults: defaults)
        #expect(store.connectionState == .signedOut)

        let recorder = SecurityFixRequestRecorder()
        transport.statusBodyHandler = { request in
            await recorder.record(request)
            switch request.url?.path {
            case "/api/auth/passkey/login/options":
                return (200, #"{"challenge":"YWJjZGVmZ2hpamtsbW5vcA","rpId":"bridge.example.com"}"#)
            default:
                return (404, #"{"error":"not found"}"#)
            }
        }

        let unassociatedCoordinator = PasskeyAuthCoordinator(
            nativePasskeyOverride: { _, url in
                throw PasskeyAuthError.domainNotAssociated(host: url.host ?? "")
            }
        )

        await store.signInWithPasskey(serverURL: "https://bridge.example.com", coordinator: unassociatedCoordinator)
        #expect(store.connectionState == .signedOut)
        #expect(store.isAuthenticatingPasskey == false)
        #expect(store.isSwitchingServer == false)
        let errorMessage = try #require(store.authError)
        #expect(errorMessage.contains("扫码配对"))
        let paths = await recorder.paths
        #expect(paths == ["/api/auth/passkey/login/options"])
        #expect(!paths.contains("/api/auth/passkey/apple-bridge"))
        #expect(!paths.contains("/api/auth/pair-codes/redeem"))
    }

    @Test("redeemPairingLink surfaces upstream 400 PAIR_CODE_INVALID cleanly and restores state")
    func redeemPairingLinkHandlesPairCodeInvalid() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = makeStore(defaults: defaults)
        #expect(store.connectionState == .signedOut)

        transport.statusBodyHandler = { request in
            #expect(request.value(forHTTPHeaderField: "Origin") == nil)
            #expect(request.value(forHTTPHeaderField: "Sec-Fetch-Site") == nil)
            return (400, #"{"error":"配对码无效或已过期，请在网页端重新生成二维码","code":"PAIR_CODE_INVALID"}"#)
        }

        let link = try #require(HCPairingLink.parse("happyclaw://pair?server=https%3A%2F%2Fclaw.example.com&code=expired_pair_code_123456"))
        await store.redeemPairingLink(link)
        #expect(store.connectionState == .signedOut)
        #expect(store.isSwitchingServer == false)
        let errorMessage = try #require(store.authError)
        #expect(errorMessage.contains("配对码"))

        // English/non-localized server message with `code: PAIR_CODE_INVALID` falls back to localized guidance.
        transport.statusBodyHandler = { _ in
            (400, #"{"error":"Invalid pair code","code":"PAIR_CODE_INVALID"}"#)
        }
        await store.redeemPairingLink(link)
        #expect(store.connectionState == .signedOut)
        let fallbackMessage = try #require(store.authError)
        #expect(fallbackMessage.contains("设置 → 安全 → Apple 客户端扫码配对"))
    }

    @Test("App Lock gates incoming URLs, pairing alerts, and system routes and clears pending confirmation on lock")
    func appLockGatesPairingIncomingURLAndSystemRoutes() async throws {
        let (defaults, suite) = try makeIsolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let lockDefaultsSuite = "hc-security-lock-\(UUID().uuidString)"
        let lockDefaults = try #require(TestDefaults.suite(named: lockDefaultsSuite))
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
        let firstDefaults = try #require(TestDefaults.suite(named: firstSuite))
        defer { firstDefaults.removePersistentDomain(forName: firstSuite) }
        let secondSuite = "hc-security-lock-b-\(UUID().uuidString)"
        let secondDefaults = try #require(TestDefaults.suite(named: secondSuite))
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
