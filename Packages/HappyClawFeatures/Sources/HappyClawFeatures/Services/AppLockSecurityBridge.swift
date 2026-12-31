import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit

final class AppLockSecurityRegistration: @unchecked Sendable {
    private(set) weak var coordinator: AppLockCoordinator?
    private let token: UUID

    @MainActor init(coordinator: AppLockCoordinator, token: UUID) {
        self.coordinator = coordinator
        self.token = token
    }

    @MainActor func invalidate() {
        coordinator?.removeSecurityBridgeObserver(token)
        coordinator = nil
    }

    deinit {
        guard let coordinator else { return }
        let token = token
        if Thread.isMainThread {
            MainActor.assumeIsolated { coordinator.removeSecurityBridgeObserver(token) }
        } else {
            Task { @MainActor in coordinator.removeSecurityBridgeObserver(token) }
        }
    }
}

enum AppLockPrimaryCredentialSyncResult: Equatable, Sendable {
    case synced(KeychainProtectionOutcome), deferredWithoutAuthContext, failed(String)
}

enum AppLockExtensionCredentialSyncResult: Equatable, Sendable {
    case synced, skippedNoExtensionStore, failed(String)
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
        let result = syncExtensionCredentialsResult(
            credentials: credentials, isLiveConnected: isLiveConnected, isAppLockEnabled: isAppLockEnabled,
            extensionStore: extensionStore, isAppLocked: isAppLocked
        )
        if case .failed = result { return false }
        return true
    }

    static func syncExtensionCredentialsResult(
        credentials: ServerCredentials?,
        isLiveConnected: Bool,
        isAppLockEnabled: Bool,
        extensionStore: (any CredentialStoring)?,
        isAppLocked: Bool = false
    ) -> AppLockExtensionCredentialSyncResult {
        guard let extensionStore else { return .skippedNoExtensionStore }
        guard isLiveConnected else {
            extensionStore.clear()
            return .synced
        }
        if isAppLocked || (credentials == nil && (isAppLockEnabled || extensionStore.hasProtectedCredentials)) {
            extensionStore.clearUnprotectedCredentials()
            return .synced
        }
        guard let credentials else {
            extensionStore.clear()
            return .synced
        }
        if isAppLockEnabled { extensionStore.clearUnprotectedCredentials() }
        do {
            try extensionStore.save(credentials, synchronizable: false, requireUserPresence: isAppLockEnabled)
            return .synced
        } catch {
            if isAppLockEnabled { extensionStore.clearUnprotectedCredentials() }
            return .failed(error.localizedDescription)
        }
    }

    private static func readableCredentials(_ store: AppStore, context: AnyObject?) -> ServerCredentials? {
        if let context { return store.keychain.load(authenticationContext: context) }
        return store.keychain.hasProtectedCredentials ? nil : store.keychain.loadUnprotected()
    }

    /// Mirrors live credentials into the shared extension Keychain without ever issuing an
    /// interactive protected Keychain read on the main thread.
    @discardableResult
    static func mirrorExtensionCredentials(
        store: AppStore,
        appLock: AppLockCoordinator = .shared,
        credentials explicitCredentials: ServerCredentials? = nil,
        extensionStore: (any CredentialStoring)? = KeychainStore.extensionStore()
    ) -> AppLockExtensionCredentialSyncResult {
        guard store.persistsSessionState, let extensionStore else { return .skippedNoExtensionStore }
        let connected = if case .connected = store.connectionState { true } else { false }
        let credentials = connected && !appLock.isLocked
            ? explicitCredentials ?? readableCredentials(store, context: appLock.lastAuthenticatedContext?.rawValue)
            : nil
        return syncExtensionCredentialsResult(
            credentials: credentials, isLiveConnected: connected, isAppLockEnabled: appLock.isEnabled,
            extensionStore: extensionStore, isAppLocked: appLock.isLocked
        )
    }

    /// Synchronizes primary Keychain credential protection level when App Lock is toggled.
    /// Never attempts interactive protected Keychain reads when `authenticationContext == nil`.
    @discardableResult
    static func syncPrimaryCredentialProtection(
        primaryStore: any CredentialStoring,
        isAppLockEnabled: Bool,
        authenticationContext: AnyObject?
    ) -> AppLockPrimaryCredentialSyncResult {
        if !isAppLockEnabled, authenticationContext == nil, primaryStore.hasProtectedCredentials {
            // Cannot downgrade a userPresence-protected item without an evaluated LAContext;
            // never delete or prompt interactively.
            return .deferredWithoutAuthContext
        }
        do {
            return .synced(try primaryStore.setUserPresenceProtection(
                isAppLockEnabled,
                authenticationContext: authenticationContext
            ))
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    /// Builds a persistence-safe widget snapshot reflecting current App Lock state.
    /// Redaction rewrites NEVER advance authentic `statusUpdatedAt` or `activityUpdatedAt` freshness
    /// timestamps (RFC-0002 §4.1); they advance only `persistedAt` and `privacyGeneration`.
    static func makePersistedSnapshot(
        base: HCSystemSnapshot,
        appLock: AppLockCoordinator,
        now: Date = Date(),
        privacyGeneration overrideGeneration: Int? = nil,
        forcePrivacyPolicyRedaction: Bool = false
    ) -> HCSystemSnapshot {
        let resolvedUpdatedAt: Date = {
            if base.updatedAt != .distantPast {
                return base.updatedAt
            }
            if let s = base.statusUpdatedAt, let a = base.activityUpdatedAt {
                return s.timeIntervalSinceReferenceDate >= a.timeIntervalSinceReferenceDate ? s : a
            }
            return base.statusUpdatedAt ?? base.activityUpdatedAt ?? .distantPast
        }()
        let resolvedRedactionState: HCSystemSnapshotContent.RedactionState = {
            if appLock.isLocked || appLock.isEnabled {
                return .locked
            }
            if forcePrivacyPolicyRedaction {
                return .privacyPolicy
            }
            return base.redactionState
        }()
        let shouldRedact = appLock.isLocked || appLock.isEnabled || resolvedRedactionState != .none
        let prepared = HCSystemSnapshot(
            schemaVersion: HCSystemSnapshot.currentSchemaVersion,
            updatedAt: resolvedUpdatedAt,
            statusUpdatedAt: base.statusUpdatedAt,
            activityUpdatedAt: base.activityUpdatedAt,
            persistedAt: now,
            accountHash: base.accountHash,
            bindingTag: base.bindingTag,
            privacyGeneration: overrideGeneration ?? base.privacyGeneration,
            connectionStatus: base.connectionStatus,
            running: base.running,
            pending: base.pending,
            recent: shouldRedact ? [] : base.recent,
            workspaces: shouldRedact ? [] : base.workspaces,
            pendingItems: shouldRedact ? [] : base.pendingItems,
            activeTasks: shouldRedact ? [] : base.activeTasks,
            redactionState: resolvedRedactionState,
            redactWhenLocked: shouldRedact,
            appLock: appLock.persistedLockState
        )
        return prepared.redactedForPersistence(
            isLocked: appLock.isLocked,
            appLock: appLock.persistedLockState,
            persistedAt: now,
            privacyGeneration: overrideGeneration ?? base.privacyGeneration
        )
    }

    /// Runs startup 5.7 legacy iCloud token cleanup, prefills server/username from a token-free
    /// synced profile when signed out, and installs the local-only App Lock observer.
    static func installStartupSecurity(
        for store: AppStore,
        appLock: AppLockCoordinator = .shared,
        attachObserver: Bool = true
    ) {
        _ = store.keychain.migrateLegacySynchronizableCredentials()
        if store.serverURLString.isEmpty, let profile = store.keychain.loadSyncedProfile() {
            store.serverURLString = profile.serverURL
            if store.loginUsername.isEmpty {
                store.loginUsername = profile.username
            }
        }
        if attachObserver { attach(store: store, appLock: appLock) }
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
        // A crash during disable can leave standard credentials under an enabled policy.
        guard !appLock.isLocked else { return .absent }
        _ = store.keychain.migrateLegacySynchronizableCredentials()
        return store.keychain.readCredentials(authenticationContext: authenticationContext)
    }

    static func applyCredentialSecurity(
        for store: AppStore, transition: AppLockStateTransition,
        extensionStoreProvider: @Sendable () -> (any CredentialStoring)?
    ) -> [AppLockPersistenceIssue] {
        guard store.persistsSessionState else { return [] }
        var issues: [AppLockPersistenceIssue] = []
        let locked = transition.targetLocked
        // Background `.lock` never prompts or uses an auth context. An `.enable` retry while locked
        // already evaluated a fresh interactive context in `updateEnabled(true)`, so pass it through
        // to converge credential protection without unlocking the screen.
        let context: AnyObject? = if locked, transition.kind != .enable {
            nil
        } else {
            transition.authenticationContext?.rawValue
        }
        let primaryWasProtected = store.keychain.hasProtectedCredentials
        let primaryOutcome: AppLockPrimaryCredentialSyncResult
        if locked, transition.kind != .enable, primaryWasProtected {
            store.keychain.clearUnprotectedCredentials()
            primaryOutcome = .synced(.userPresenceProtected)
        } else {
            primaryOutcome = syncPrimaryCredentialProtection(
                primaryStore: store.keychain, isAppLockEnabled: transition.targetEnabled, authenticationContext: context
            )
            if case .failed(let message) = primaryOutcome {
                issues.append(.primaryCredentialProtectionFailed(message))
            }
            // `.deferredWithoutAuthContext` is preserved as non-blocking for context-free authenticators
            // and the removed-passcode lockout escape path.
        }

        // On disable, never downgrade extension credentials if primary downgrade failed.
        if !transition.targetEnabled, case .failed = primaryOutcome {
            return issues
        }

        let connected = if case .connected = store.connectionState { true } else { false }
        let extensionStore = extensionStoreProvider()
        let canReadForMirror = connected && extensionStore != nil && (!locked || transition.kind == .enable)
        let credentials = canReadForMirror ? readableCredentials(store, context: context) : nil
        let effectiveLockedForExtension = locked && !(transition.kind == .enable && credentials != nil)
        if case .failed(let message) = syncExtensionCredentialsResult(
            credentials: credentials, isLiveConnected: connected, isAppLockEnabled: transition.targetEnabled,
            extensionStore: extensionStore, isAppLocked: effectiveLockedForExtension
        ) {
            issues.append(.extensionCredentialSyncFailed(message))
            // Compensate: if disable already downgraded primary credentials, restore protection
            // immediately so the retained lock policy never leaves primary credentials unprotected.
            if !transition.targetEnabled, primaryWasProtected, case .synced(.deviceOnlyStandard) = primaryOutcome {
                if case .failed(let rollbackMessage) = syncPrimaryCredentialProtection(
                    primaryStore: store.keychain, isAppLockEnabled: true, authenticationContext: context
                ) {
                    issues.append(.primaryCredentialProtectionFailed(rollbackMessage))
                }
            }
        }
        return issues
    }

    static func applyPostStateChangeEffects(
        for store: AppStore, coordinator: AppLockCoordinator, enabledToggled: Bool, didUnlock: Bool,
        publishSnapshot: @MainActor (AppStore, AppLockCoordinator) -> Void = { $0.publishSystemSnapshot(appLock: $1) }
    ) {
        if coordinator.effectiveIsLocked || coordinator.isEnabled {
            HCSpotlightIndexBridge.invalidateIndex()
        }
        guard store.persistsSessionState else { return }
        if enabledToggled {
            store.sharedData.pushController?.preferencesChanged(lockEnabled: coordinator.isEnabled)
        }
        publishSnapshot(store, coordinator)
        // Standard credentials only need a deferred restore on the transition out of lock.
        guard !coordinator.isLocked, store.apiClient == nil, case .signedOut = store.connectionState,
              store.keychain.hasProtectedCredentials || (didUnlock && store.keychain.loadUnprotected() != nil) else { return }
        let context = coordinator.lastAuthenticatedContext
        if let environment = store.appEnvironment {
            guard environment.activeStore === store else { return }
            environment.restoreSavedAccountSession(authenticationContext: context, appLock: coordinator)
        } else {
            Task { @MainActor [weak store] in
                await store?.restoreSavedSessionNow(authenticationContext: context?.rawValue)
            }
        }
    }

    // A replacement environment can outlive the handoff through its retiring sessions.
    private static let registrations = NSMapTable<AppLockCoordinator, AppLockSecurityRegistration>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .weakMemory
    )

    static func attach(
        environment: AppEnvironment,
        appLock: AppLockCoordinator = .shared,
        extensionStoreProvider: @escaping @Sendable () -> (any CredentialStoring)? = { KeychainStore.extensionStore() },
        publishSnapshot: @escaping @MainActor (AppStore, AppLockCoordinator) -> Void = { $0.publishSystemSnapshot(appLock: $1) }
    ) -> AppLockSecurityRegistration {
        registrations.object(forKey: appLock)?.invalidate()
        let token = observe(appLock, resolve: { [weak environment] in environment?.activeStore },
                            extensionStoreProvider: extensionStoreProvider, publishSnapshot: publishSnapshot)
        let registration = AppLockSecurityRegistration(coordinator: appLock, token: token)
        registrations.setObject(registration, forKey: appLock)
        return registration
    }

    // The observer closures alone retain this attachment. Removing their token
    // drops the weak reference synchronously without ObjC autorelease-pool lag.
    private final class Attachment {
        weak var coordinator: AppLockCoordinator?
        weak var store: AppStore?

        init(store: AppStore, coordinator: AppLockCoordinator) {
            self.store = store
            self.coordinator = coordinator
        }
    }

    private struct WeakAttachment {
        weak var store: AppStore?
        weak var attachment: Attachment?
    }

    private static var attachments: [ObjectIdentifier: WeakAttachment] = [:]

    static func attachedCoordinator(for store: AppStore) -> AppLockCoordinator? {
        let key = ObjectIdentifier(store)
        guard let entry = attachments[key], entry.store === store,
              let coordinator = entry.attachment?.coordinator else {
            attachments.removeValue(forKey: key)
            return nil
        }
        return coordinator
    }

    @discardableResult
    static func attach(
        store: AppStore,
        appLock: AppLockCoordinator = .shared,
        extensionStoreProvider: @escaping @Sendable () -> (any CredentialStoring)? = { KeychainStore.extensionStore() }
    ) -> UUID {
        attachments = attachments.filter { $0.value.store != nil && $0.value.attachment != nil }
        let attachment = Attachment(store: store, coordinator: appLock)
        attachments[ObjectIdentifier(store)] = WeakAttachment(store: store, attachment: attachment)
        return observe(appLock, resolve: { attachment.store }, extensionStoreProvider: extensionStoreProvider,
                       publishSnapshot: { $0.publishSystemSnapshot(appLock: $1) })
    }

    private static func observe(
        _ appLock: AppLockCoordinator, resolve: @escaping @MainActor () -> AppStore?,
        extensionStoreProvider: @escaping @Sendable () -> (any CredentialStoring)?,
        publishSnapshot: @escaping @MainActor (AppStore, AppLockCoordinator) -> Void
    ) -> UUID {
        var lastObservedEnabled = appLock.isEnabled
        var lastObservedLocked = appLock.isLocked
        return appLock.addSecurityBridgeObserver(onPersistSecurity: { _, transition in
            guard let store = resolve() else { return [] }
            return applyCredentialSecurity(for: store, transition: transition, extensionStoreProvider: extensionStoreProvider)
        }, onStateDidChange: { coordinator in
            let toggled = lastObservedEnabled != coordinator.isEnabled
            let didUnlock = lastObservedLocked && !coordinator.isLocked
            lastObservedLocked = coordinator.isLocked
            lastObservedEnabled = coordinator.isEnabled
            guard let store = resolve() else { return }
            applyPostStateChangeEffects(for: store, coordinator: coordinator, enabledToggled: toggled,
                                        didUnlock: didUnlock, publishSnapshot: publishSnapshot)
        })
    }
}
