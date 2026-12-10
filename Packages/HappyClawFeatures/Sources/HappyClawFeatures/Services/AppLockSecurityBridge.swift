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
    /// - When not live-connected: clears extension credentials completely.
    /// - When locked (or when App Lock is enabled and credentials cannot be read without interactive
    ///   auth): strips only plaintext credentials and preserves any existing userPresence-protected
    ///   extension item so locking in the background never wipes Share Extension credentials.
    /// - When App Lock is enabled with readable credentials: clears plaintext first, then writes a
    ///   `SecAccessControl(.userPresence)` protected item (fail-closed if unsupported).
    /// - When App Lock is disabled: mirrors standard `ThisDeviceOnly` credentials for seamless sharing.
    @discardableResult
    static func syncExtensionCredentials(
        credentials: ServerCredentials?,
        isLiveConnected: Bool,
        isAppLockEnabled: Bool,
        extensionStore: (any CredentialStoring)?,
        isAppLocked: Bool = false
    ) -> Bool {
        guard let extensionStore else { return true }
        guard isLiveConnected else {
            extensionStore.clear()
            return true
        }
        if isAppLocked || (isAppLockEnabled && credentials == nil) {
            // Never wipe an existing userPresence-protected extension item on lock or non-interactive read miss.
            extensionStore.clearUnprotectedCredentials()
            return true
        }
        guard let credentials else {
            if extensionStore.hasProtectedCredentials {
                extensionStore.clearUnprotectedCredentials()
                return true
            }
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

    /// Mirrors live credentials into the shared extension Keychain without ever issuing an
    /// interactive protected Keychain read on the main thread.
    static func mirrorExtensionCredentials(
        store: AppStore,
        appLock: AppLockCoordinator = .shared,
        credentials explicitCredentials: ServerCredentials? = nil,
        extensionStore: (any CredentialStoring)? = KeychainStore.extensionStore()
    ) {
        // 临时会话不能修改系统扩展存储；退出真实账号时由身份清理路径删除其扩展凭据。
        guard store.persistsSessionState else { return }
        guard case .connected = store.connectionState else {
            extensionStore?.clear()
            return
        }
        if appLock.isLocked {
            extensionStore?.clearUnprotectedCredentials()
            return
        }
        let authContext = appLock.lastAuthenticatedContext?.rawValue
        let creds: ServerCredentials?
        if let explicitCredentials {
            creds = explicitCredentials
        } else if let authContext {
            creds = store.keychain.load(authenticationContext: authContext)
        } else if store.keychain.hasProtectedCredentials {
            creds = nil
        } else {
            creds = store.keychain.loadUnprotected()
        }
        _ = syncExtensionCredentials(
            credentials: creds,
            isLiveConnected: true,
            isAppLockEnabled: appLock.isEnabled,
            extensionStore: extensionStore,
            isAppLocked: false
        )
    }

    /// Synchronizes primary Keychain credential protection level when App Lock is toggled.
    /// Never attempts interactive protected Keychain reads when `authenticationContext == nil`.
    @discardableResult
    static func syncPrimaryCredentialProtection(
        primaryStore: any CredentialStoring,
        isAppLockEnabled: Bool,
        authenticationContext: AnyObject?
    ) -> KeychainProtectionOutcome {
        if !isAppLockEnabled, authenticationContext == nil, primaryStore.hasProtectedCredentials {
            // Cannot downgrade a userPresence-protected item without an evaluated LAContext;
            // never delete or prompt interactively.
            return .userPresenceProtected
        }
        do {
            return try primaryStore.setUserPresenceProtection(
                isAppLockEnabled,
                authenticationContext: authenticationContext
            )
        } catch {
            return primaryStore.hasProtectedCredentials ? .userPresenceProtected : .noCredentials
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
        readCredentialsForRestore(store: store, authenticationContext: authenticationContext, appLock: appLock).credentials
    }

    /// The single credential read of a restore (RFC-0001 R0-6.4), keeping the Keychain's
    /// "not readable yet" apart from "nothing saved" (R0-6.5).
    static func readCredentialsForRestore(
        store: AppStore,
        authenticationContext: AnyObject?,
        appLock: AppLockCoordinator = .shared
    ) -> CredentialReadResult {
        _ = store.keychain.migrateLegacySynchronizableCredentials()
        if authenticationContext == nil, appLock.isLocked, store.keychain.hasProtectedCredentials {
            return .absent
        }
        return store.keychain.readCredentials(authenticationContext: authenticationContext)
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
            guard let store, store.persistsSessionState else { return }
            let authContext = coordinator.lastAuthenticatedContext?.rawValue
            let isLiveConnected = if case .connected = store.connectionState { true } else { false }
            let extensionStore = extensionStoreProvider()
            if coordinator.isLocked {
                // On lock / while locked: NEVER read protected Keychain data on the main thread.
                // Strip only plaintext copies and preserve existing userPresence-protected items.
                if store.keychain.hasProtectedCredentials {
                    store.keychain.clearUnprotectedCredentials()
                } else if coordinator.isEnabled {
                    _ = syncPrimaryCredentialProtection(
                        primaryStore: store.keychain,
                        isAppLockEnabled: true,
                        authenticationContext: nil
                    )
                }
                if isLiveConnected {
                    extensionStore?.clearUnprotectedCredentials()
                } else {
                    extensionStore?.clear()
                }
            } else {
                _ = syncPrimaryCredentialProtection(
                    primaryStore: store.keychain,
                    isAppLockEnabled: coordinator.isEnabled,
                    authenticationContext: authContext
                )
                let credentials: ServerCredentials?
                if let authContext {
                    credentials = store.keychain.load(authenticationContext: authContext)
                } else if store.keychain.hasProtectedCredentials {
                    credentials = nil
                } else {
                    credentials = store.keychain.loadUnprotected()
                }
                _ = syncExtensionCredentials(
                    credentials: credentials,
                    isLiveConnected: isLiveConnected,
                    isAppLockEnabled: coordinator.isEnabled,
                    extensionStore: extensionStore,
                    isAppLocked: false
                )
            }
            store.publishSystemSnapshot(appLock: coordinator)
            // Cold-start case only: if protected Keychain credentials could not be read before
            // unlocking (no live client yet), resume restoration once using the freshly authenticated context.
            if !coordinator.isLocked,
               store.apiClient == nil,
               case .signedOut = store.connectionState,
               store.keychain.hasProtectedCredentials {
                if let environment = store.appEnvironment {
                    // 旧 store 的观察器不能恢复或覆盖当前账号；独立 store 才走旧恢复入口。
                    guard environment.activeStore === store else { return }
                    environment.restoreSavedAccountSession(authenticationContext: coordinator.lastAuthenticatedContext)
                } else {
                    Task { @MainActor [weak store] in
                        await store?.restoreSavedSessionNow(authenticationContext: authContext)
                    }
                }
            }
        }
    }
}
