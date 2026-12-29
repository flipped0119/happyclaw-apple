import Foundation
import HappyClawFeatureSupport
import HappyClawKit
import Testing

private final class LockDestination: AppLockStateStoring, @unchecked Sendable {
    var state: HCAppLockState?
    var failure: String?
    var writes = 0
    var unreadable = false

    func load() -> HCAppLockState? { unreadable ? nil : state }
    func clear() { state = nil }
    func save(_ state: HCAppLockState) throws {
        writes += 1
        if let failure {
            throw NSError(domain: "AppLock", code: 1, userInfo: [NSLocalizedDescriptionKey: failure])
        }
        self.state = state
    }
}

@MainActor
private final class LockEvents {
    var values: [String] = []
}

@MainActor
@Suite struct AppLockPersistenceTests {
    private func defaults() throws -> UserDefaults {
        try #require(TestDefaults.suite(named: "AppLockPersistence-\(UUID().uuidString)"))
    }

    @Test func singleStoreFailureDoesNotCommitEnableOrDelay() async throws {
        let storage = LockDestination()
        let preferences = try defaults()
        let lock = AppLockCoordinator(userDefaults: preferences, lockStateStore: storage, authenticator: { _ in .succeeded })
        storage.failure = "offline"
        let failure = AppLockMutationResult.failed(reason: .persistenceFailed([.primaryLockStateWriteFailed("offline")]))
        #expect(await lock.updateEnabled(true) == failure)
        #expect(!lock.isEnabled)
        #expect(!preferences.bool(forKey: "happyclaw.apple.app_lock_enabled.v1"))
        #expect(await lock.setEnabled(true) == false)
        storage.failure = nil
        #expect(await lock.setEnabled(true))
        storage.failure = "offline"
        #expect(await lock.updateLockDelay(.fiveMinutes) == failure)
        #expect(lock.lockDelay == .immediate)
        #expect(lock.lastMutationResult == failure)
        #expect(lock.lastError != nil)
        storage.failure = nil
        #expect(await lock.retryPendingConvergence() == .persisted)
        #expect(lock.lockDelay == .fiveMinutes)
    }

    @Test(arguments: [true, false])
    func eitherDestinationCanRecover(primaryFails: Bool) async throws {
        let primary = LockDestination()
        let mirror = LockDestination()
        let composite = CompositeAppLockStateStore(primary: primary, mirror: mirror)
        let lock = AppLockCoordinator(userDefaults: try defaults(), lockStateStore: composite, authenticator: { _ in .succeeded })
        let broken = primaryFails ? primary : mirror
        let issue: AppLockPersistenceIssue = primaryFails ? .primaryLockStateWriteFailed("write") : .sharedMirrorLockStateWriteFailed("write")
        broken.failure = "write"
        #expect(await lock.updateEnabled(true) == .partiallyPersisted(issues: [issue]))
        #expect(lock.isEnabled)
        lock.reconcilePersistedState()
        #expect(lock.pendingPersistenceIssues == [issue])
        #expect(await lock.setEnabled(true) == false)
        #expect(primary.writes == 2)
        primary.failure = "write"
        mirror.failure = "write"
        #expect(await lock.updateEnabled(true) == .failed(reason: .persistenceFailed([
            .primaryLockStateWriteFailed("write"), .sharedMirrorLockStateWriteFailed("write")
        ])))
        #expect(lock.isEnabled && lock.hasPendingPersistenceConvergence)
        primary.failure = nil
        mirror.failure = nil
        #expect(await lock.updateEnabled(true) == .persisted)
        #expect(primary.state == mirror.state)
        #expect(!lock.hasPendingPersistenceConvergence)
        let count = primary.writes
        #expect(await lock.retryPendingConvergence() == .persisted)
        #expect(primary.writes == count)

        broken.failure = "write"
        #expect(await lock.updateLockDelay(.oneMinute) == .partiallyPersisted(issues: [issue]))
        #expect(lock.lockDelay == .oneMinute)
        #expect(await lock.setLockDelay(.oneMinute) == false)
        broken.failure = nil
        #expect(await lock.setLockDelay(.oneMinute))
        #expect(primary.state?.delaySeconds == 60)
        #expect(primary.state == mirror.state)
        #expect(!lock.hasPendingPersistenceConvergence)
    }

    @Test(arguments: [true, false])
    func staleDisabledMirrorCannotUndoPartialEnable(protectedCredentials: Bool) async throws {
        let migratedKey = "happyclaw.apple.app_lock_migrated_to_keychain.v1"
        let enabledKey = "happyclaw.apple.app_lock_enabled.v1"
        let primary = LockDestination()
        let mirror = LockDestination()
        let composite = CompositeAppLockStateStore(primary: primary, mirror: mirror)
        let preferences = try defaults()
        let lock = AppLockCoordinator(userDefaults: preferences, lockStateStore: composite, authenticator: { _ in .succeeded })
        #expect(await lock.updateLockDelay(.fiveMinutes) == .persisted)
        mirror.failure = "offline"
        #expect(await lock.updateEnabled(true) == .partiallyPersisted(issues: [.sharedMirrorLockStateWriteFailed("offline")]))
        #expect(primary.state?.enabled == true && mirror.state?.enabled == false)
        #expect(preferences.bool(forKey: migratedKey) && preferences.bool(forKey: enabledKey))

        // Isolate each source of protection evidence on restart.
        let restartDefaults = protectedCredentials ? try defaults() : preferences
        primary.unreadable = true
        primary.failure = "offline"
        let relaunched = AppLockCoordinator(
            userDefaults: restartDefaults, lockStateStore: composite, authenticator: { _ in .succeeded },
            hasProtectedCredentialsProvider: { protectedCredentials }
        )
        #expect(relaunched.isEnabled && relaunched.isLocked && relaunched.autoPromptPending)
        #expect(relaunched.lockDelay == .immediate && relaunched.persistedLockState.lastActiveAt == nil)
        #expect(relaunched.hasPendingPersistenceConvergence)
        #expect(relaunched.lastMutationResult == .partiallyPersisted(issues: relaunched.pendingPersistenceIssues))
        #expect(relaunched.lastError != nil)
        #expect(restartDefaults.bool(forKey: migratedKey) && restartDefaults.bool(forKey: enabledKey))

        // Leave only the migration flag as evidence on the next launch.
        restartDefaults.removeObject(forKey: enabledKey)
        mirror.unreadable = true
        let second = AppLockCoordinator(userDefaults: restartDefaults, lockStateStore: composite)
        #expect(second.isEnabled && second.isLocked && second.lockDelay == .immediate)

        primary.unreadable = false
        mirror.unreadable = false
        primary.failure = nil
        mirror.failure = nil
        #expect(await relaunched.retryPendingConvergence() == .persisted)
        #expect(!relaunched.hasPendingPersistenceConvergence)
        #expect(primary.state == HCAppLockState(enabled: true) && mirror.state == primary.state)
    }

    @Test func reconciliationReplacesPendingDisableWhenMigrationEvidenceAppears() async throws {
        let primary = LockDestination()
        let mirror = LockDestination()
        mirror.state = HCAppLockState(enabled: false, delaySeconds: 300)
        let preferences = try defaults()
        let lock = AppLockCoordinator(
            userDefaults: preferences, lockStateStore: CompositeAppLockStateStore(primary: primary, mirror: mirror),
            authenticator: { _ in .succeeded }
        )
        #expect(!lock.isEnabled && lock.hasPendingPersistenceConvergence)
        preferences.set(true, forKey: "happyclaw.apple.app_lock_migrated_to_keychain.v1")
        lock.reconcilePersistedState()
        #expect(lock.isEnabled && lock.isLocked && lock.autoPromptPending)
        #expect(lock.lockDelay == .immediate && lock.hasPendingPersistenceConvergence)
        #expect(await lock.retryPendingConvergence() == .persisted)
        #expect(primary.state == HCAppLockState(enabled: true) && mirror.state == primary.state)
    }

    @Test func disableCommitsSecurityBeforeLockStateAndUnlock() async throws {
        let primary = LockDestination()
        let mirror = LockDestination()
        let lock = AppLockCoordinator(
            userDefaults: try defaults(), lockStateStore: CompositeAppLockStateStore(primary: primary, mirror: mirror),
            authenticator: { _ in .succeeded }
        )
        #expect(await lock.setEnabled(true))
        lock.lockIfEnabled()
        let events = LockEvents()
        let observer = NotificationCenter.default.addObserver(
            forName: AppLockCoordinator.didUnlockNotification, object: nil, queue: nil
        ) { note in
            guard (note.object as? AppLockCoordinator) === lock else { return }
            MainActor.assumeIsolated { events.values.append("notification") }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        lock.addUnlockObserver { events.values.append("unlock") }
        let token = lock.addSecurityBridgeObserver(onPersistSecurity: { coordinator, transition in
            if transition.kind == .disable {
                // Crash-safe commit order: lock-state stores still hold enabled=true during credential downgrade.
                #expect(coordinator.isLocked && coordinator.isEnabled)
                #expect(!transition.targetLocked)
                #expect(primary.state?.enabled == true && mirror.state?.enabled == true)
                events.values.append("security-disable")
            } else if transition.kind == .enable {
                events.values.append("security-rollback")
            }
            return []
        }, onStateDidChange: { _ in events.values.append("state") })
        defer { lock.removeStateChangeObserver(token) }

        primary.failure = "primary"
        mirror.failure = "mirror"
        #expect(await lock.setEnabled(false) == false)
        #expect(events.values == ["security-disable", "security-rollback"])
        #expect(lock.isLocked && lock.isEnabled && primary.state?.enabled == true && mirror.state?.enabled == true)
        events.values.removeAll()
        primary.failure = nil
        #expect(await lock.updateEnabled(false) == .partiallyPersisted(issues: [.sharedMirrorLockStateWriteFailed("mirror")]))
        #expect(events.values == ["security-disable", "security-rollback"])
        #expect(lock.isLocked && lock.isEnabled && primary.state?.enabled == true && mirror.state?.enabled == true)
        events.values.removeAll()
        mirror.failure = nil
        #expect(await lock.retryPendingConvergence() == .persisted)
        #expect(events.values == ["security-disable", "notification", "unlock", "state"])
        #expect(primary.state?.enabled == false && mirror.state?.enabled == false)
        #expect(!lock.hasPendingPersistenceConvergence && !lock.isLocked && !lock.isEnabled)
    }

    @Test func unlockPersistsTimestampBeforePublishing() async throws {
        let store = LockDestination()
        store.state = HCAppLockState(enabled: true)
        let lock = AppLockCoordinator(userDefaults: try defaults(), lockStateStore: store, authenticator: { _ in .succeeded })
        let events = LockEvents()
        lock.addSecurityBridgeObserver(onPersistSecurity: { coordinator, transition in
            #expect(transition.kind == .unlock && coordinator.isLocked)
            #expect(store.state?.lastActiveAt != nil)
            events.values.append("security")
            return []
        }, onStateDidChange: { _ in events.values.append("state") })
        lock.addUnlockObserver { events.values.append("unlock") }
        await lock.unlock()
        #expect(events.values == ["security", "unlock", "state"])
    }

    @Test func removedPasscodeStillReportsPersistenceFailure() async throws {
        let store = LockDestination()
        store.state = HCAppLockState(enabled: true)
        store.failure = "write"
        let lock = AppLockCoordinator(userDefaults: try defaults(), lockStateStore: store, authenticator: { _ in .unavailable("无密码") })
        var migrated = false
        lock.addSecurityBridgeObserver(onPersistSecurity: { coordinator, transition in
            migrated = coordinator.isLocked && transition.authenticationContext == nil && store.writes == 1
            return []
        }, onStateDidChange: { _ in })
        #expect(await lock.updateEnabled(false) == .failed(reason: .persistenceFailed([.primaryLockStateWriteFailed("write")])))
        #expect(migrated && !lock.isLocked && !lock.isEnabled)
        #expect(lock.hasPendingPersistenceConvergence)
        store.failure = nil
        #expect(await lock.retryPendingConvergence() == .persisted)
        #expect(lock.lastError == "无密码，已自动关闭应用锁")
    }

    @Test func lockedPartialEnableRetryKeepsGraceTimestampNil() async throws {
        let primary = LockDestination()
        let mirror = LockDestination()
        let composite = CompositeAppLockStateStore(primary: primary, mirror: mirror)
        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let lock = AppLockCoordinator(
            userDefaults: try defaults(), lockStateStore: composite,
            authenticator: { _ in .succeeded }, wallNow: { fixedNow }
        )
        #expect(await lock.updateLockDelay(.fiveMinutes) == .persisted)
        mirror.failure = "mirror"
        #expect(await lock.updateEnabled(true) == .partiallyPersisted(issues: [.sharedMirrorLockStateWriteFailed("mirror")]))
        lock.lockIfEnabled()
        #expect(lock.isLocked && primary.state?.lastActiveAt == nil)
        mirror.failure = nil
        #expect(await lock.retryPendingConvergence() == .persisted)
        #expect(lock.isLocked)
        #expect(primary.state?.lastActiveAt == nil && mirror.state?.lastActiveAt == nil)
        #expect(primary.state?.requiresAuthentication(at: fixedNow) == true)
        #expect(mirror.state?.requiresAuthentication(at: fixedNow) == true)
    }

    @Test func disableNeverWritesDisabledPolicyWhenSecurityMigrationFails() async throws {
        let primary = LockDestination()
        let mirror = LockDestination()
        let composite = CompositeAppLockStateStore(primary: primary, mirror: mirror)
        let preferences = try defaults()
        let lock = AppLockCoordinator(userDefaults: preferences, lockStateStore: composite, authenticator: { _ in .succeeded })
        #expect(await lock.updateEnabled(true) == .persisted)
        lock.lockIfEnabled()
        let primaryWritesBeforeDisable = primary.writes
        let mirrorWritesBeforeDisable = mirror.writes
        var failSecurity = true
        let token = lock.addSecurityBridgeObserver(onPersistSecurity: { _, _ in
            failSecurity ? [.primaryCredentialProtectionFailed("cred")] : []
        }, onStateDidChange: { _ in })
        defer { lock.removeStateChangeObserver(token) }

        #expect(await lock.updateEnabled(false) == .partiallyPersisted(issues: [.primaryCredentialProtectionFailed("cred")]))
        #expect(lock.isEnabled && lock.isLocked)
        // Lock-state stores were never touched with enabled=false, eliminating any crash window.
        #expect(primary.writes == primaryWritesBeforeDisable && mirror.writes == mirrorWritesBeforeDisable)
        #expect(primary.state?.enabled == true && mirror.state?.enabled == true)
        #expect(primary.state?.lastActiveAt == nil && mirror.state?.lastActiveAt == nil)

        // Simulated relaunch from the same storage must remain enabled and locked.
        let relaunched = AppLockCoordinator(userDefaults: preferences, lockStateStore: composite, authenticator: { _ in .succeeded })
        #expect(relaunched.isEnabled && relaunched.isLocked)

        failSecurity = false
        #expect(await lock.retryPendingConvergence() == .persisted)
        #expect(!lock.isEnabled && !lock.isLocked && primary.state?.enabled == false && mirror.state?.enabled == false)
    }

    @Test func outstandingCredentialIssuesSurviveLockStateWriteFailures() async throws {
        let store = LockDestination()
        let lock = AppLockCoordinator(userDefaults: try defaults(), lockStateStore: store, authenticator: { _ in .succeeded })
        var failSecurity = true
        let token = lock.addSecurityBridgeObserver(onPersistSecurity: { _, _ in
            failSecurity ? [.primaryCredentialProtectionFailed("cred")] : []
        }, onStateDidChange: { _ in })
        defer { lock.removeStateChangeObserver(token) }

        #expect(await lock.updateEnabled(true) == .partiallyPersisted(issues: [.primaryCredentialProtectionFailed("cred")]))
        store.failure = "disk"
        #expect(await lock.updateEnabled(true) == .failed(reason: .persistenceFailed([
            .primaryLockStateWriteFailed("disk"), .primaryCredentialProtectionFailed("cred")
        ])))
        #expect(await lock.updateEnabled(false) == .partiallyPersisted(issues: [
            .primaryCredentialProtectionFailed("cred")
        ]))
        store.failure = nil
        #expect(await lock.updateLockDelay(.oneMinute) == .partiallyPersisted(issues: [.primaryCredentialProtectionFailed("cred")]))
        failSecurity = false
        #expect(await lock.updateLockDelay(.oneMinute) == .persisted)
        #expect(!lock.hasPendingPersistenceConvergence)
    }

    @Test(arguments: [true, false])
    func relaunchAfterPartialEnablePreservesPendingConvergence(primaryFails: Bool) async throws {
        let primary = LockDestination()
        let mirror = LockDestination()
        let composite = CompositeAppLockStateStore(primary: primary, mirror: mirror)
        let preferences = try defaults()
        let lock = AppLockCoordinator(userDefaults: preferences, lockStateStore: composite, authenticator: { _ in .succeeded })
        let broken = primaryFails ? primary : mirror
        broken.failure = "unavailable"
        let expectedIssue: AppLockPersistenceIssue = primaryFails
            ? .primaryLockStateWriteFailed("unavailable")
            : .sharedMirrorLockStateWriteFailed("unavailable")
        #expect(await lock.updateEnabled(true) == .partiallyPersisted(issues: [expectedIssue]))

        // Recreate coordinator from the same diverged composite store (simulated process restart).
        let relaunched = AppLockCoordinator(userDefaults: preferences, lockStateStore: composite, authenticator: { _ in .succeeded })
        #expect(relaunched.isEnabled && relaunched.isLocked)
        #expect(relaunched.hasPendingPersistenceConvergence)
        // Retrying while the broken destination is still unavailable must not short-circuit to .persisted.
        #expect(await relaunched.updateEnabled(true) == .partiallyPersisted(issues: [expectedIssue]))
        #expect(relaunched.hasPendingPersistenceConvergence)
        // Once the destination recovers, retry repairs the stale destination and converges.
        broken.failure = nil
        #expect(await relaunched.retryPendingConvergence() == .persisted)
        #expect(!relaunched.hasPendingPersistenceConvergence)
        #expect(primary.state != nil && primary.state == mirror.state)
    }
}
