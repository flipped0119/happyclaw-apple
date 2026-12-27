import Foundation
import HappyClawCore
import HappyClawKit
import HappyClawSession
import Testing
@testable import HappyClawFeatures
import HappyClawFeatureSupport

/// RFC-0001 Stage 1 stream C (#98): App Lock gating of external entries, pairing confirmation
/// flags and account-scoped pending routes.
@MainActor
@Suite("Auth entry gates (#98)")
struct AuthEntryGateTests {
    private final class Clock: @unchecked Sendable {
        var instant = ContinuousClock.now
    }

    private final class MemoryLockStore: AppLockStateStoring, @unchecked Sendable {
        var state: HCAppLockState?
        func load() -> HCAppLockState? { state }
        func save(_ state: HCAppLockState) throws { self.state = state }
        func clear() { state = nil }
    }

    private final class EmptyCredentials: CredentialStoring, @unchecked Sendable {
        func save(_ credentials: ServerCredentials) throws {}
        func load() -> ServerCredentials? { nil }
        func clear() {}
    }

    private func makeLock(clock: Clock) async -> AppLockCoordinator {
        let defaults = TestDefaults.suite(named: "auth-entry-gate-\(UUID().uuidString)")!
        let lock = AppLockCoordinator(
            userDefaults: defaults,
            lockStateStore: MemoryLockStore(),
            authenticator: { _ in .succeeded },
            now: { clock.instant }
        )
        _ = await lock.setEnabled(true)
        _ = await lock.setLockDelay(.oneMinute)
        await lock.unlock()
        return lock
    }

    @Test("5.4: an external entry after the grace period expires sees the app locked")
    func externalEntryAfterGraceLocks() async {
        let clock = Clock()
        let lock = await makeLock(clock: clock)
        let scene = UUID()
        lock.sceneDidChangePhase(scene, to: .active)
        lock.sceneDidChangePhase(scene, to: .background)
        #expect(lock.isLocked == false)

        clock.instant = clock.instant.advanced(by: .seconds(120))
        // No window has reported `.active` yet: an intent / URL / push tap arrives first.
        #expect(lock.isLocked == false)
        #expect(lock.effectiveIsLocked == true)
        #expect(lock.isLocked == true)
    }

    @Test("5.4: an external entry inside the grace period stays unlocked")
    func externalEntryInsideGraceStaysUnlocked() async {
        let clock = Clock()
        let lock = await makeLock(clock: clock)
        let scene = UUID()
        lock.sceneDidChangePhase(scene, to: .active)
        lock.sceneDidChangePhase(scene, to: .background)
        clock.instant = clock.instant.advanced(by: .seconds(20))
        #expect(lock.refreshForExternalEntry() == false)
        #expect(lock.isLocked == false)
    }

    @Test("5.4: a deep link after grace expiry is queued instead of routed")
    func deepLinkAfterGraceIsQueued() async throws {
        let clock = Clock()
        let lock = await makeLock(clock: clock)
        let scene = UUID()
        lock.sceneDidChangePhase(scene, to: .active)
        lock.sceneDidChangePhase(scene, to: .background)
        clock.instant = clock.instant.advanced(by: .seconds(120))

        let store = AppStore(
            keychain: EmptyCredentials(),
            userDefaults: TestDefaults.suite(named: "auth-entry-gate-store-\(UUID().uuidString)")!,
            cloudStore: InMemoryKeyValueCloudStore(),
            stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("hc-auth-gate-\(UUID().uuidString)"),
            autoRestore: false,
            enableWebSocket: false
        )
        let url = try #require(URL(string: "happyclaw://tab/automations"))
        store.handleIncomingURL(url, appLock: lock)
        #expect(lock.isLocked == true)
        #expect(store.pendingSystemRoute == HCSystemRoute.parse(url))
    }

    @Test("5.5: public plaintext pairing links are flagged and cannot connect")
    func plaintextPairingIsBlocked() throws {
        let link = HCPairingLink(serverURL: try #require(URL(string: "http://claw.example.com:3000")), code: "c0de_c0de_c0de_1234")
        let confirmation = HCPairConfirmation(link: link, existingServerURLs: [])
        #expect(confirmation.isPlaintextPublic)
        #expect(confirmation.canConnect == false)
        // Same verdict as the login form.
        #expect(ServerURLPolicy.evaluate("http://claw.example.com:3000")?.isBlockedByATS == true)
        #expect(confirmation.message == ServerURLPolicy.publicPlaintextBlockedMessage)
    }

    @Test("5.5: HTTPS and LAN pairing links are allowed")
    func secureOrLocalPairingIsAllowed() throws {
        for raw in ["https://claw.example.com", "http://nas.local:3000"] {
            let link = HCPairingLink(serverURL: try #require(URL(string: raw)), code: "c0de_c0de_c0de_1234")
            let confirmation = HCPairConfirmation(link: link, existingServerURLs: [])
            #expect(confirmation.isPlaintextPublic == false, "\(raw)")
            #expect(confirmation.canConnect, "\(raw)")
            #expect(confirmation.isDestructive == false)
            #expect(confirmation.confirmTitle == "连接")
        }
    }

    @Test("5.5: pairing while signed in warns that the current account is replaced")
    func pairingWarnsAboutReplacedAccount() throws {
        let link = HCPairingLink(serverURL: try #require(URL(string: "https://other.example.com")), code: "c0de_c0de_c0de_1234")
        let confirmation = HCPairConfirmation(link: link, existingServerURLs: [], currentAccount: "alice @ claw.example.com")
        #expect(confirmation.isDestructive)
        #expect(confirmation.confirmTitle == "退出并连接")
        #expect(confirmation.message.contains("alice @ claw.example.com"))
    }

    @Test("5.10: a route queued for one account is dropped for another")
    func pendingRouteIsAccountScoped() {
        let registry = SceneRegistry()
        let accountA = AccountSessionID()
        let accountB = AccountSessionID()
        registry.enqueuePendingRoute(.tab(.automations), accountSessionID: accountA)
        #expect(registry.takePendingRoute(for: accountB, allowSignedOutRoute: true) == nil)
        #expect(registry.takePendingRoute(for: accountA, allowSignedOutRoute: true) == .tab(.automations))
    }

    private func makeStore(_ handler: @escaping StubHTTPTransport.Handler) -> AppStore {
        AppStore(
            keychain: EmptyCredentials(),
            userDefaults: TestDefaults.suite(named: "auth-entry-pair-\(UUID().uuidString)")!,
            cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: StubHTTPTransport(handler: handler),
            stateCacheDirectory: FileManager.default.temporaryDirectory.appendingPathComponent("hc-auth-pair-\(UUID().uuidString)"),
            autoRestore: false,
            enableWebSocket: false
        )
    }

    nonisolated private static func respond(_ request: URLRequest, status: Int, json: String) -> (Data, HTTPURLResponse) {
        (Data(json.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil,
                                          headerFields: ["Content-Type": "application/json"])!)
    }

    @Test("5.5: presentPairingLink marks the confirmation destructive only while connected")
    func presentPairingLinkReflectsCurrentAccount() async throws {
        let lock = await makeLock(clock: Clock())
        let link = HCPairingLink(serverURL: try #require(URL(string: "https://other.example.com")), code: "c0de_c0de_c0de_1234")
        let store = makeStore { _ in throw URLError(.notConnectedToInternet) }

        store.presentPairingLink(link, appLock: lock)
        #expect(store.pendingPairConfirmation?.isDestructive == false)

        store.serverURLString = "https://claw.example.com"
        store.currentUser = UserPublic(id: "alice", username: "alice")
        store.connectionState = .connected(demo: false)
        store.presentPairingLink(link, appLock: lock)
        let confirmation = try #require(store.pendingPairConfirmation)
        #expect(confirmation.isDestructive)
        #expect(confirmation.message.contains("alice @ claw.example.com"))
    }

    @Test("5.10: a rejected or failed pairing keeps the queued route")
    func failedPairingKeepsQueuedRoute() async throws {
        let store = makeStore { request in Self.respond(request, status: 410, json: #"{"error":"expired"}"#) }
        store.pendingSystemRoute = .tab(.automations)

        let blocked = HCPairingLink(serverURL: try #require(URL(string: "http://claw.example.com:3000")), code: "c0de_c0de_c0de_1234")
        await store.redeemPairingLink(blocked)
        #expect(store.pendingSystemRoute == .tab(.automations))

        let expired = HCPairingLink(serverURL: try #require(URL(string: "https://claw.example.com")), code: "c0de_c0de_c0de_1234")
        await store.redeemPairingLink(expired)
        #expect(store.authError != nil)
        #expect(store.pendingSystemRoute == .tab(.automations))
    }

    @Test("5.10: an accepted pairing code drops routes queued for the old account, even if validation later fails")
    func acceptedPairingClearsQueuedRoute() async throws {
        let store = makeStore { request in
            if request.url?.path == "/api/auth/pair-codes/redeem" {
                return Self.respond(request, status: 200, json: #"{"success":true,"user":{"id":"bob","username":"bob","role":"member","status":"active"},"session_token":"fixture"}"#)
            }
            throw URLError(.notConnectedToInternet)
        }
        store.pendingSystemRoute = .tab(.automations)
        let link = HCPairingLink(serverURL: try #require(URL(string: "https://claw.example.com")), code: "c0de_c0de_c0de_1234")
        await store.redeemPairingLink(link)
        #expect(store.pendingSystemRoute == nil)
    }
}
