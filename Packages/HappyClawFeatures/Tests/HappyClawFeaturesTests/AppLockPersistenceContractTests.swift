import Foundation
import HappyClawCore
import HappyClawDemoTesting
import HappyClawFeatureSupport
import HappyClawKit
import Security
import Testing
@testable import HappyClawFeatures

private final class LockItemBacking: KeychainSecItemBacking, @unchecked Sendable {
    var unavailable = false
    private var data: Data?

    func add(_ query: [String: Any]) -> OSStatus {
        if unavailable { return errSecInteractionNotAllowed }
        data = query[kSecValueData as String] as? Data
        return errSecSuccess
    }

    func update(_ query: [String: Any], attributes: [String: Any]) -> OSStatus { add(attributes) }
    func copyMatching(_ query: [String: Any]) -> (OSStatus, AnyObject?) {
        guard let data else { return (errSecItemNotFound, nil) }
        return (errSecSuccess, data as NSData)
    }
    func delete(_ query: [String: Any]) -> OSStatus {
        data = nil
        return errSecSuccess
    }
    func createUserPresenceAccessControl(protection: CFTypeRef) -> (SecAccessControl?, OSStatus) {
        (nil, errSecParam)
    }
}

private final class ContractCredentials: CredentialStoring, @unchecked Sendable {
    var value: ServerCredentials?
    var hasProtectedCredentials = false
    var rejectProtection = false
    var rejectSave = false
    var clears = 0
    var protections = 0
    var saves = 0
    var receivedContext = false

    var reads = 0
    func load() -> ServerCredentials? {
        reads += 1
        return value
    }
    func save(_ credentials: ServerCredentials) throws {
        try save(credentials, synchronizable: false, requireUserPresence: false)
    }
    func save(_ credentials: ServerCredentials, synchronizable: Bool, requireUserPresence: Bool) throws {
        saves += 1
        if rejectSave { throw failure("extension") }
        value = credentials
        hasProtectedCredentials = requireUserPresence
    }
    func clear() {
        clears += 1
        value = nil
        hasProtectedCredentials = false
    }
    func clearUnprotectedCredentials() {
        if !hasProtectedCredentials { value = nil }
    }
    func setUserPresenceProtection(_ enabled: Bool, authenticationContext: AnyObject?) throws -> KeychainProtectionOutcome {
        protections += 1
        receivedContext = authenticationContext != nil
        if rejectProtection { throw failure("primary") }
        guard value != nil else { return .noCredentials }
        hasProtectedCredentials = enabled
        return enabled ? .userPresenceProtected : .deviceOnlyStandard
    }
    private func failure(_ message: String) -> NSError {
        NSError(domain: "CredentialContract", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}

@MainActor
private final class ContractFixture {
    let defaults: UserDefaults
    let primary = ContractCredentials()
    let shared = ContractCredentials()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let server = "https://claw.example.com"

    init() throws {
        defaults = try #require(TestDefaults.suite(named: "AppLockContract-\(UUID().uuidString)"))
    }

    func environment() -> AppEnvironment {
        AppEnvironment(
            keychain: primary, userDefaults: defaults, cloudStore: InMemoryKeyValueCloudStore(),
            httpTransport: FakeHub(), stateCacheDirectory: directory, autoRestore: false,
            enableWebSocket: false, registerAsActive: false, wireSystemServices: false
        )
    }

    func coordinator(_ storage: (any AppLockStateStoring)? = nil) -> AppLockCoordinator {
        AppLockCoordinator(userDefaults: defaults, lockStateStore: storage, contextAuthenticator: { _ in
            (.succeeded, HCAuthContextBox(NSObject()))
        })
    }

    func connect(_ environment: AppEnvironment, user: String) async -> AppStore {
        let (close, session) = environment.replaceSession(serverURL: server, username: user)
        await close?.value
        primary.value = ServerCredentials(serverURL: server, username: user, sessionToken: "test-\(user)")
        session.store.connectionState = .connected(demo: false)
        return session.store
    }
}

@MainActor
private final class UnlockCount {
    var value = 0
}

@MainActor
@Suite struct AppLockPersistenceContractTests {
    @Test func onlyActiveStorePublishesAndMirrorsAcrossAccountChanges() async throws {
        let fixture = try ContractFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let env = fixture.environment()
        let lock = fixture.coordinator()
        let shared = fixture.shared
        var publications: [ObjectIdentifier] = []
        env.appLockSecurityRegistration = AppLockSecurityBridge.attach(
            environment: env, appLock: lock, extensionStoreProvider: { shared },
            publishSnapshot: { store, _ in publications.append(ObjectIdentifier(store)) }
        )
        var retained = [env.signedOutStore]
        for user in ["a", "b", "a"] {
            let active = await fixture.connect(env, user: user)
            retained.append(active)
            publications.removeAll()
            let clears = shared.clears
            let saves = shared.saves
            if lock.isEnabled {
                await lock.unlock()
            } else {
                #expect(await lock.setEnabled(true))
            }
            #expect(shared.saves == saves + 1)
            #expect(shared.value?.username == user)
            lock.lockIfEnabled()
            #expect(shared.clears == clears)
            #expect(shared.hasProtectedCredentials && shared.value?.username == user)
            #expect(publications == [ObjectIdentifier(active), ObjectIdentifier(active)])
        }
        await env.closeCurrentSession(reason: .signOut(forceDiscardOutbox: true))?.value
        publications.removeAll()
        let clears = shared.clears
        await lock.unlock()
        #expect(shared.clears == clears + 1)
        #expect(publications == [ObjectIdentifier(env.signedOutStore)])
        let active = await fixture.connect(env, user: "a")
        publications.removeAll()
        lock.lockIfEnabled()
        await lock.unlock()
        #expect(shared.value?.username == "a")
        #expect(shared.clears == clears + 1)
        #expect(publications == [ObjectIdentifier(active), ObjectIdentifier(active)])
        withExtendedLifetime(retained) {}
        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test func registrationReplacementAndReleaseRemoveBothCallbacks() async throws {
        let fixture = try ContractFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let lock = fixture.coordinator()
        let first = fixture.environment()
        let obsolete = ContractCredentials()
        let previous = first.installAppLockSecurityBridge(appLock: lock, extensionStoreProvider: { obsolete })
        let shared = fixture.shared
        weak var released: AppEnvironment?
        weak var captured: ContractCredentials?
        do {
            let next = fixture.environment()
            released = next
            let marker = ContractCredentials()
            captured = marker
            next.appLockSecurityRegistration = AppLockSecurityBridge.attach(
                environment: next, appLock: lock, extensionStoreProvider: { shared },
                publishSnapshot: { [marker] _, _ in marker.clear() }
            )
            #expect(await lock.setEnabled(true))
            #expect(marker.clears == 1 && obsolete.clears == 0 && shared.clears == 1)
            withExtendedLifetime(next) {}
        }
        #expect(released == nil)
        #expect(captured == nil)
        lock.lockIfEnabled()
        #expect(shared.clears == 1 && obsolete.clears == 0)
        withExtendedLifetime(previous) {}
        first.installAppLockSecurityBridge(appLock: lock, extensionStoreProvider: { obsolete })
        first.installAppLockSecurityBridge(appLock: lock, extensionStoreProvider: { shared })
        await lock.unlock()
        #expect(shared.clears == 2 && obsolete.clears == 0)
        first.uninstallAppLockSecurityBridge()
        lock.lockIfEnabled()
        #expect(shared.clears == 2)
    }

    @Test(arguments: [true, false])
    func keychainFailuresPropagateThroughBridge(withMirror: Bool) async throws {
        let fixture = try ContractFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let env = fixture.environment()
        _ = await fixture.connect(env, user: "a")
        let a = LockItemBacking()
        let b = LockItemBacking()
        let primary = KeychainAppLockStore(backing: a)
        let composite = CompositeAppLockStateStore(primary: primary, mirror: KeychainAppLockStore(backing: b))
        let storage: any AppLockStateStoring = if withMirror { composite } else { primary }
        let lock = fixture.coordinator(storage)
        let shared = fixture.shared
        env.installAppLockSecurityBridge(appLock: lock, extensionStoreProvider: { shared })
        let reason = NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed)).localizedDescription
        let primaryIssue = AppLockPersistenceIssue.primaryLockStateWriteFailed(reason)
        let mirrorIssue = AppLockPersistenceIssue.sharedMirrorLockStateWriteFailed(reason)
        let failure = AppLockMutationResult.failed(reason: .persistenceFailed(withMirror ? [primaryIssue, mirrorIssue] : [primaryIssue]))
        a.unavailable = true
        b.unavailable = true
        #expect(await lock.updateEnabled(true) == failure)
        #expect(!lock.isEnabled && shared.saves == 0)
        if withMirror {
            b.unavailable = false
            #expect(await lock.updateEnabled(true) == .partiallyPersisted(issues: [primaryIssue]))
            a.unavailable = false
            b.unavailable = true
            #expect(await lock.updateEnabled(true) == .partiallyPersisted(issues: [mirrorIssue]))
            #expect(lock.isEnabled && shared.hasProtectedCredentials)
        }
        a.unavailable = false
        b.unavailable = false
        #expect(await lock.retryPendingConvergence() == .persisted)
        #expect(lock.isEnabled && !lock.hasPendingPersistenceConvergence)
        a.unavailable = true
        let delay = await lock.updateLockDelay(.oneMinute)
        #expect(delay == (withMirror ? .partiallyPersisted(issues: [primaryIssue]) : failure))
        #expect(lock.lockDelay == (withMirror ? .oneMinute : .immediate))
        a.unavailable = false
        #expect(await lock.retryPendingConvergence() == .persisted)
        lock.lockIfEnabled()
        let count = UnlockCount()
        let token = observeUnlock(lock, count)
        defer { NotificationCenter.default.removeObserver(token) }
        a.unavailable = true
        let disable = await lock.updateEnabled(false)
        #expect(disable == (withMirror ? .partiallyPersisted(issues: [primaryIssue]) : failure))
        #expect(lock.isLocked && lock.isEnabled && count.value == 0)
        a.unavailable = false
        #expect(await lock.retryPendingConvergence() == .persisted)
        #expect(count.value == 1 && !lock.isEnabled && !lock.isLocked)
        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    enum Recovery: CaseIterable, Sendable { case reprotect, fallback, disable }

    @Test(arguments: Recovery.allCases)
    func interruptedDisableDefersRestoreUntilUnlock(recovery: Recovery) async throws {
        let fixture = try ContractFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let storage = CompositeAppLockStateStore(
            primary: KeychainAppLockStore(backing: LockItemBacking()),
            mirror: KeychainAppLockStore(backing: LockItemBacking())
        )
        let primary = fixture.primary
        let shared = fixture.shared
        do {
            let env = fixture.environment()
            let lock = fixture.coordinator(storage)
            _ = await fixture.connect(env, user: "a")
            env.installAppLockSecurityBridge(appLock: lock, extensionStoreProvider: { shared })
            #expect(await lock.updateEnabled(true) == .persisted)
            #expect(primary.hasProtectedCredentials && storage.load()?.enabled == true)
            await env.closeCurrentSession(reason: .cancelled)?.value
        }

        // Stop disable after the credential downgrade, before either policy write.
        _ = try primary.setUserPresenceProtection(false, authenticationContext: NSObject())
        #expect(!primary.hasProtectedCredentials && primary.loadUnprotected() != nil)
        let relaunchedLock = fixture.coordinator(storage)
        let relaunchedEnv = fixture.environment()
        relaunchedEnv.installAppLockSecurityBridge(appLock: relaunchedLock, extensionStoreProvider: { shared })
        let store = relaunchedEnv.signedOutStore
        #expect(relaunchedLock.isEnabled && relaunchedLock.isLocked)
        let reads = primary.reads
        #expect(AppLockSecurityBridge.readCredentialsForRestore(
            store: store, authenticationContext: NSObject(), appLock: relaunchedLock
        ) == .absent)
        #expect(AppLockSecurityBridge.loadCredentialsForRestore(
            store: store, authenticationContext: nil, appLock: relaunchedLock
        ) == nil)
        #expect(relaunchedEnv.restoreSavedAccountSession() == nil)
        #expect(primary.reads == reads)
        #expect(relaunchedEnv.currentSession == nil && store.connectionState == .signedOut)

        if recovery == .disable {
            #expect(await relaunchedLock.updateEnabled(false) == .persisted)
        } else {
            primary.rejectProtection = recovery == .fallback
            await relaunchedLock.unlock()
        }
        #expect(!relaunchedLock.isLocked)
        #expect(primary.hasProtectedCredentials == (recovery == .reprotect))
        #expect(relaunchedEnv.currentSession != nil)
        await relaunchedEnv.closeCurrentSession(reason: .cancelled)?.value

        if recovery == .disable {
            // A later settings change while already unlocked must not restore again.
            #expect(primary.loadUnprotected() != nil)
            #expect(await relaunchedLock.updateLockDelay(.oneMinute) == .persisted)
            #expect(relaunchedEnv.currentSession == nil)
        }
    }

    @Test func bothCredentialFailuresBlockDisableUntilRetry() async throws {
        let fixture = try ContractFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let env = fixture.environment()
        let store = await fixture.connect(env, user: "a")
        let lockStateStore = CompositeAppLockStateStore(
            primary: KeychainAppLockStore(backing: LockItemBacking()),
            mirror: KeychainAppLockStore(backing: LockItemBacking())
        )
        let lock = fixture.coordinator(lockStateStore)
        let primary = fixture.primary
        let shared = fixture.shared
        let id = AppLockSecurityBridge.attach(store: store, appLock: lock, extensionStoreProvider: { shared })
        primary.rejectProtection = true
        shared.rejectSave = true
        let partial = AppLockMutationResult.partiallyPersisted(issues: [
            .primaryCredentialProtectionFailed("primary"), .extensionCredentialSyncFailed("extension")
        ])
        #expect(await lock.updateEnabled(true) == partial)
        #expect(lock.isEnabled && lock.hasPendingPersistenceConvergence)
        #expect(await lock.updateLockDelay(.oneMinute) == partial)
        #expect(lock.pendingPersistenceIssues == partial.issues)
        primary.rejectProtection = false
        shared.rejectSave = false
        #expect(await lock.setEnabled(true))
        #expect(primary.hasProtectedCredentials && shared.hasProtectedCredentials)
        lock.lockIfEnabled()
        let count = UnlockCount()
        let token = observeUnlock(lock, count)
        defer { NotificationCenter.default.removeObserver(token) }
        primary.rejectProtection = true
        shared.rejectSave = true
        // When primary downgrade fails during disable, extension downgrade is skipped to prevent split-brain.
        #expect(await lock.updateEnabled(false) == .partiallyPersisted(issues: [.primaryCredentialProtectionFailed("primary")]))
        #expect(primary.receivedContext && count.value == 0 && lock.isLocked && lock.isEnabled)
        #expect(primary.hasProtectedCredentials && shared.hasProtectedCredentials)
        let relaunched = fixture.coordinator(lockStateStore)
        #expect(relaunched.isEnabled && relaunched.isLocked)
        lock.reconcilePersistedState()
        #expect(lock.pendingPersistenceIssues == [.primaryCredentialProtectionFailed("primary")])
        // Allowing primary to downgrade while extension still fails must roll primary back to protected.
        primary.rejectProtection = false
        #expect(await lock.retryPendingConvergence() == .partiallyPersisted(issues: [.extensionCredentialSyncFailed("extension")]))
        #expect(primary.hasProtectedCredentials && shared.hasProtectedCredentials)
        #expect(count.value == 0 && lock.isLocked && lock.isEnabled)
        shared.rejectSave = false
        #expect(await lock.retryPendingConvergence() == .persisted)
        #expect(!primary.hasProtectedCredentials && !shared.hasProtectedCredentials)
        #expect(count.value == 1 && !lock.isLocked && !lock.hasPendingPersistenceConvergence)
        lock.removeStateChangeObserver(id)
        primary.rejectProtection = true
        let attempts = primary.protections
        #expect(await lock.setEnabled(true))
        #expect(primary.protections == attempts)
        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test func disablePartialFailuresNeverDowngradeSurvivingCredentialStore() async throws {
        let fixture = try ContractFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let env = fixture.environment()
        let store = await fixture.connect(env, user: "a")
        let primaryBacking = LockItemBacking()
        let mirrorBacking = LockItemBacking()
        let lockStateStore = CompositeAppLockStateStore(
            primary: KeychainAppLockStore(backing: primaryBacking),
            mirror: KeychainAppLockStore(backing: mirrorBacking)
        )
        let lock = fixture.coordinator(lockStateStore)
        let primary = fixture.primary
        let shared = fixture.shared
        let id = AppLockSecurityBridge.attach(store: store, appLock: lock, extensionStoreProvider: { shared })
        defer { lock.removeStateChangeObserver(id) }

        #expect(await lock.updateEnabled(true) == .persisted)
        #expect(primary.hasProtectedCredentials && shared.hasProtectedCredentials)
        lock.lockIfEnabled()

        // 1. Primary downgrade fails while extension is writable -> extension must NOT be downgraded.
        primary.rejectProtection = true
        shared.rejectSave = false
        #expect(await lock.updateEnabled(false) == .partiallyPersisted(issues: [.primaryCredentialProtectionFailed("primary")]))
        #expect(primary.hasProtectedCredentials && shared.hasProtectedCredentials)
        #expect(fixture.coordinator(lockStateStore).isEnabled)

        // 2. Primary downgrade succeeds while extension fails -> primary must be rolled back to protected.
        primary.rejectProtection = false
        shared.rejectSave = true
        #expect(await lock.retryPendingConvergence() == .partiallyPersisted(issues: [.extensionCredentialSyncFailed("extension")]))
        #expect(primary.hasProtectedCredentials && shared.hasProtectedCredentials)
        #expect(fixture.coordinator(lockStateStore).isEnabled)

        // 3. Both credentials downgrade cleanly, then lock-state mirror write fails -> both credentials roll back.
        shared.rejectSave = false
        mirrorBacking.unavailable = true
        let mirrorReason = NSError(domain: NSOSStatusErrorDomain, code: Int(errSecInteractionNotAllowed)).localizedDescription
        #expect(await lock.retryPendingConvergence() == .partiallyPersisted(issues: [.sharedMirrorLockStateWriteFailed(mirrorReason)]))
        #expect(primary.hasProtectedCredentials && shared.hasProtectedCredentials)
        #expect(lock.isEnabled && lock.isLocked)
        let relaunched = fixture.coordinator(lockStateStore)
        #expect(relaunched.isEnabled && relaunched.isLocked)

        // 4. All stores healthy -> disable converges cleanly.
        mirrorBacking.unavailable = false
        #expect(await lock.retryPendingConvergence() == .persisted)
        #expect(!primary.hasProtectedCredentials && !shared.hasProtectedCredentials)
        #expect(!lock.isEnabled && !lock.isLocked)
        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    @Test func lockedEnableRetryDoesNotCertifyFailedExtensionSync() async throws {
        let fixture = try ContractFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let env = fixture.environment()
        let store = await fixture.connect(env, user: "a")
        let lockStateStore = CompositeAppLockStateStore(
            primary: KeychainAppLockStore(backing: LockItemBacking()),
            mirror: KeychainAppLockStore(backing: LockItemBacking())
        )
        let lock = fixture.coordinator(lockStateStore)
        let primary = fixture.primary
        let shared = fixture.shared
        let id = AppLockSecurityBridge.attach(store: store, appLock: lock, extensionStoreProvider: { shared })
        defer { lock.removeStateChangeObserver(id) }

        #expect(await lock.updateLockDelay(.fiveMinutes) == .persisted)
        shared.rejectSave = true
        #expect(await lock.updateEnabled(true) == .partiallyPersisted(issues: [.extensionCredentialSyncFailed("extension")]))
        #expect(primary.hasProtectedCredentials && !shared.hasProtectedCredentials)
        lock.lockIfEnabled()
        #expect(lock.isLocked)

        // Retrying while locked when extension still rejects must NOT certify convergence.
        #expect(await lock.retryPendingConvergence() == .partiallyPersisted(issues: [.extensionCredentialSyncFailed("extension")]))
        #expect(lock.isLocked && lock.hasPendingPersistenceConvergence && !shared.hasProtectedCredentials)

        // Once extension recovers, locked retry writes protected extension credentials and keeps grace nil.
        shared.rejectSave = false
        #expect(await lock.retryPendingConvergence() == .persisted)
        #expect(lock.isLocked && !lock.hasPendingPersistenceConvergence)
        #expect(primary.hasProtectedCredentials && shared.hasProtectedCredentials)
        #expect(lockStateStore.load()?.lastActiveAt == nil)
        await env.closeCurrentSession(reason: .cancelled)?.value
    }

    private func observeUnlock(_ lock: AppLockCoordinator, _ count: UnlockCount) -> any NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: AppLockCoordinator.didUnlockNotification, object: nil, queue: nil) { note in
            guard (note.object as? AppLockCoordinator) === lock else { return }
            MainActor.assumeIsolated { count.value += 1 }
        }
    }
}
