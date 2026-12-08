import Foundation
import HappyClawCore
import HappyClawKit

/// Isolated lock-state store backed by a test `UserDefaults` suite when legacy unit tests construct
/// `AppLockCoordinator(userDefaults: isolatedSuite)` without injecting an explicit `AppLockStateStoring`.
/// Production (`UserDefaults.standard`) ALWAYS uses `KeychainAppLockStore.defaultAppStore()`.
final class UserDefaultsBackedAppLockStore: AppLockStateStoring, @unchecked Sendable {
    private static let blobKey = "happyclaw.apple.app_lock_state_blob.v1"
    private let defaults: UserDefaults

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func load() -> HCAppLockState? {
        guard let data = defaults.data(forKey: Self.blobKey) else { return nil }
        return try? JSONDecoder().decode(HCAppLockState.self, from: data)
    }

    func save(_ state: HCAppLockState) throws {
        let data = try JSONEncoder().encode(state)
        defaults.set(data, forKey: Self.blobKey)
    }

    func clear() {
        defaults.removeObject(forKey: Self.blobKey)
    }
}

/// Bridges `AppLockCoordinator` state transitions to:
/// 1. Dual-item Keychain credential protection (`SecAccessControl(.userPresence)` vs standard local);
/// 2. Clearing plaintext Share Extension credentials whenever App Lock is enabled;
/// 3. Republishing redacted/unredacted widget snapshots (`redactWhenLocked`).
///
/// Strictly performs local-only work on unlock and lock transitions (0 REST requests for an active session).
@MainActor
enum AppLockSecurityBridge {
    /// Applies App Lock credential policy to the shared extension Keychain store.
    /// - When App Lock is enabled: immediately clears any unprotected plaintext extension token,
    ///   then writes a `SecAccessControl(.userPresence)` protected item (fail-closed if unsupported).
    /// - When App Lock is disabled: mirrors standard `ThisDeviceOnly` credentials for seamless sharing.
    @discardableResult
    static func syncExtensionCredentials(
        credentials: ServerCredentials?,
        isLiveConnected: Bool,
        isAppLockEnabled: Bool,
        extensionStore: (any CredentialStoring)?
    ) -> Bool {
        guard let extensionStore else { return true }
        guard isLiveConnected, let credentials else {
            extensionStore.clear()
            return true
        }
        if isAppLockEnabled {
            // 5.1: Always clear plaintext extension token first; only keep a userPresence-protected copy.
            extensionStore.clearUnprotectedCredentials()
            do {
                try extensionStore.save(credentials, synchronizable: false, requireUserPresence: true)
                return true
            } catch {
                // Extension store is fail-closed: leave plaintext cleared on unsupported environments.
                extensionStore.clearUnprotectedCredentials()
                return false
            }
        } else {
            do {
                try extensionStore.save(credentials, synchronizable: false, requireUserPresence: false)
                return true
            } catch {
                return false
            }
        }
    }

    /// Synchronizes primary Keychain credential protection level when App Lock is toggled.
    @discardableResult
    static func syncPrimaryCredentialProtection(
        primaryStore: any CredentialStoring,
        isAppLockEnabled: Bool,
        authenticationContext: AnyObject?
    ) -> KeychainProtectionOutcome {
        do {
            return try primaryStore.setUserPresenceProtection(
                isAppLockEnabled,
                authenticationContext: authenticationContext
            )
        } catch {
            return .noCredentials
        }
    }

    /// Builds a persistence-safe widget snapshot reflecting current App Lock state.
    static func makePersistedSnapshot(
        base: HCSystemSnapshot,
        appLock: AppLockCoordinator
    ) -> HCSystemSnapshot {
        let nowSnapshot = HCSystemSnapshot(
            updatedAt: Date(),
            running: base.running,
            pending: base.pending,
            recent: base.recent
        )
        return nowSnapshot.redactedForPersistence(
            isLocked: appLock.isLocked,
            appLock: appLock.persistedLockState
        )
    }

    /// Runs startup 5.7 legacy iCloud token cleanup, prefills server/username from a token-free
    /// synced profile when signed out, and installs the local-only App Lock observer.
    static func installStartupSecurity(
        for store: AppStore,
        appLock: AppLockCoordinator = .shared
    ) {
        _ = store.keychain.migrateLegacySynchronizableCredentials()
        if store.serverURLString.isEmpty, let profile = store.keychain.loadSyncedProfile() {
            store.serverURLString = profile.serverURL
            if store.loginUsername.isEmpty {
                store.loginUsername = profile.username
            }
        }
        _ = attach(store: store, appLock: appLock)
    }

    /// Loads credentials for session restoration without triggering a duplicate biometric prompt
    /// while App Lock is still locked on cold start.
    static func loadCredentialsForRestore(
        store: AppStore,
        authenticationContext: AnyObject?,
        appLock: AppLockCoordinator = .shared
    ) -> ServerCredentials? {
        _ = store.keychain.migrateLegacySynchronizableCredentials()
        if authenticationContext == nil, appLock.isLocked, store.keychain.hasProtectedCredentials {
            return nil
        }
        return store.keychain.load(authenticationContext: authenticationContext)
    }

    /// Attaches a weak observer from `appLock` to `store` so lock/unlock/enable/disable transitions
    /// update Keychain protection and widget snapshots locally without triggering any REST calls.
    @discardableResult
    static func attach(
        store: AppStore,
        appLock: AppLockCoordinator = .shared,
        extensionStoreProvider: @escaping @Sendable () -> (any CredentialStoring)? = { KeychainStore.extensionStore() }
    ) -> UUID {
        appLock.addStateChangeObserver { [weak store] coordinator in
            guard let store else { return }
            let authContext = coordinator.lastAuthenticatedContext?.rawValue
            let isLiveConnected: Bool
            let isDemoConnection: Bool
            switch store.connectionState {
            case .connected(demo: false):
                isLiveConnected = true
                isDemoConnection = false
            case .connected(demo: true):
                isLiveConnected = false
                isDemoConnection = true
            case .signedOut, .authenticating:
                isLiveConnected = false
                isDemoConnection = false
            }
            if !isDemoConnection {
                _ = syncPrimaryCredentialProtection(
                    primaryStore: store.keychain,
                    isAppLockEnabled: coordinator.isEnabled,
                    authenticationContext: authContext
                )
                let credentials = store.keychain.load(authenticationContext: authContext)
                _ = syncExtensionCredentials(
                    credentials: credentials,
                    isLiveConnected: isLiveConnected,
                    isAppLockEnabled: coordinator.isEnabled,
                    extensionStore: extensionStoreProvider()
                )
            }
            store.publishSystemSnapshot(appLock: coordinator)
            // Cold-start case only: if protected Keychain credentials could not be read before
            // unlocking (no live client yet), resume restoration once using the freshly authenticated context.
            if !coordinator.isLocked,
               store.apiClient == nil,
               case .signedOut = store.connectionState,
               store.keychain.hasProtectedCredentials {
                Task { @MainActor [weak store] in
                    await store?.restoreSavedSessionNow(authenticationContext: authContext)
                }
            }
        }
    }
}
