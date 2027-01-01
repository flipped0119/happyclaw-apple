import Foundation
import HappyClawCore
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession
#if canImport(UIKit)
import UIKit
#endif

/// Injectable runtime boundary for post-login notification authorization and APNs/badge bootstrap (`FLP-501`).
@MainActor
struct HCNotificationBootstrapDependencies {
    var refreshAuthorizationStatus: @MainActor () async -> APNsPushCenter.AuthorizationState
    var requestNotificationAuthorization: @MainActor () async -> Bool
    var registerForRemoteNotificationsSilently: @MainActor () -> Void
    var hasRemoteRegistrationError: @MainActor () -> Bool
    var deviceTokenHex: @MainActor () -> String?
    var isBuildPushCapable: @MainActor () -> Bool
    var isNotificationCenterAvailable: @MainActor () -> Bool
    var isAutomatedTestProcess: @MainActor () -> Bool
    var isForegroundForPrompt: @MainActor (SceneRegistry) -> Bool
    var syncTokenToServer: @MainActor (AccountSession, String) async -> Void

    static let live = HCNotificationBootstrapDependencies(
        refreshAuthorizationStatus: {
            await APNsPushCenter.shared.refreshAuthorizationStatus()
            return APNsPushCenter.shared.authorizationState
        },
        requestNotificationAuthorization: {
            await APNsPushCenter.shared.requestNotificationAuthorization()
        },
        registerForRemoteNotificationsSilently: {
            APNsPushCenter.shared.registerForRemoteNotificationsSilently()
        },
        hasRemoteRegistrationError: {
            APNsPushCenter.shared.lastRegistrationFailed
        },
        deviceTokenHex: {
            APNsPushCenter.shared.deviceTokenHex
        },
        isBuildPushCapable: {
            APNsPushCenter.shared.isBuildPushCapable
        },
        isNotificationCenterAvailable: {
            UserNotificationCenterAvailability.isAvailable()
        },
        isAutomatedTestProcess: {
            HCNotificationAutoPromptPolicy.isAutomatedTestProcess()
        },
        isForegroundForPrompt: { registry in
            #if canImport(UIKit)
            guard UIApplication.shared.applicationState == .active else {
                return false
            }
            #endif
            return registry.hasActiveScene
        },
        syncTokenToServer: { session, tokenHex in
            await session.store.syncAPNsTokenToServer(tokenHex)
        }
    )
}

/// Process-level state owned by `AppEnvironment` for coordinating `FLP-501` notification bootstrap
/// without adding any members to frozen `AppStore`.
@MainActor
final class HCNotificationBootstrapState {
    struct UnlockObservation {
        let sessionID: AccountSessionID
        weak var appLock: AppLockCoordinator?
        let observerToken: UUID
        weak var taskScope: AccountTaskScope?
        let cancelHookToken: UUID
    }

    struct RegistrationOwnership {
        let sessionID: AccountSessionID
        weak var taskScope: AccountTaskScope?
        let cancelHookToken: UUID
    }

    /// Test-only dependency override; `nil` uses `HCNotificationBootstrapDependencies.live`.
    var dependenciesOverride: HCNotificationBootstrapDependencies?
    var inFlightSessionID: AccountSessionID?
    var inFlightTask: Task<Void, Never>?
    var pendingRecheckSessionID: AccountSessionID?
    weak var pendingRecheckAppLock: AppLockCoordinator?
    var deferredForActiveSceneSessionID: AccountSessionID?
    weak var deferredForActiveSceneAppLock: AppLockCoordinator?
    var silentlyRegisteredSessionID: AccountSessionID?
    var unlockObservation: UnlockObservation?
    /// Tracks which active `AccountSession` initiated the latest OS remote-notification registration
    /// so neither cached-token syncs nor delayed `didRegisterForRemoteNotificationsWithDeviceToken`
    /// callbacks can upload until the active session passes eligibility and claims ownership.
    var registrationOwnership: RegistrationOwnership?

    func clearUnlockObservation(matching sessionID: AccountSessionID? = nil) {
        guard let current = unlockObservation else { return }
        if let sessionID, current.sessionID != sessionID { return }
        unlockObservation = nil
        current.appLock?.removeUnlockObserver(current.observerToken)
        current.taskScope?.removeCancellationHook(current.cancelHookToken)
    }

    func clearRegistrationOwnership(matching sessionID: AccountSessionID? = nil) {
        guard let current = registrationOwnership else { return }
        if let sessionID, current.sessionID != sessionID { return }
        registrationOwnership = nil
        current.taskScope?.removeCancellationHook(current.cancelHookToken)
    }
}

@MainActor
extension AppEnvironment {
    /// Schedules post-login/post-unlock notification permission bootstrap and silent APNs/badge sync
    /// for `session`. Single-flight per `AccountSession` and strictly scoped to `session.taskScope`
    /// so sign-out or account switches cancel any in-flight work immediately.
    @discardableResult
    func scheduleNotificationBootstrapIfNeeded(
        for session: AccountSession,
        appLock: AppLockCoordinator? = nil
    ) -> Task<Void, Never>? {
        guard let deps = activeNotificationBootstrapDependencies() else {
            return nil
        }
        guard isEligibleForNotificationBootstrap(session: session, dependencies: deps) else {
            return nil
        }

        let resolvedLock = appLock ?? appLockSecurityRegistration?.coordinator ?? .shared
        if resolvedLock.effectiveIsLocked {
            deferNotificationBootstrapUntilUnlock(for: session, appLock: resolvedLock)
            return nil
        }

        if notificationBootstrap.inFlightSessionID == session.id,
           let existing = notificationBootstrap.inFlightTask {
            // Preserve foreground-resume revocation/state checks that arrive while a prior
            // bootstrap pass (e.g. token upload) is still in flight.
            notificationBootstrap.pendingRecheckSessionID = session.id
            notificationBootstrap.pendingRecheckAppLock = resolvedLock
            return existing
        }

        if notificationBootstrap.deferredForActiveSceneSessionID == session.id {
            notificationBootstrap.deferredForActiveSceneSessionID = nil
            notificationBootstrap.deferredForActiveSceneAppLock = nil
        }
        notificationBootstrap.clearUnlockObservation(matching: session.id)

        let sessionID = session.id
        notificationBootstrap.inFlightSessionID = sessionID
        notificationBootstrap.pendingRecheckSessionID = nil
        notificationBootstrap.pendingRecheckAppLock = nil
        let task = session.taskScope.spawn { [weak self, weak session, weak resolvedLock] in
            defer {
                if let self, self.notificationBootstrap.inFlightSessionID == sessionID {
                    self.notificationBootstrap.inFlightSessionID = nil
                    self.notificationBootstrap.inFlightTask = nil
                    if self.notificationBootstrap.pendingRecheckSessionID == sessionID {
                        self.notificationBootstrap.pendingRecheckSessionID = nil
                        self.notificationBootstrap.pendingRecheckAppLock = nil
                    }
                }
            }
            guard let self, let session, let initialLock = resolvedLock else { return }
            var activeLock = initialLock
            while true {
                await self.runNotificationBootstrap(for: session, appLock: activeLock, dependencies: deps)
                guard self.notificationBootstrap.pendingRecheckSessionID == sessionID,
                      self.currentSession === session,
                      !session.isClosed,
                      session.taskScope.isActive else {
                    break
                }
                let nextLock = self.notificationBootstrap.pendingRecheckAppLock ?? activeLock
                self.notificationBootstrap.pendingRecheckSessionID = nil
                self.notificationBootstrap.pendingRecheckAppLock = nil
                activeLock = nextLock
                if activeLock.effectiveIsLocked {
                    self.deferNotificationBootstrapUntilUnlock(for: session, appLock: activeLock)
                    break
                }
            }
        }
        notificationBootstrap.inFlightTask = task
        return task
    }

    /// Resumes a permission prompt that was deferred because no scene was `.active` yet (e.g.
    /// background launch, fast cold-start restore before scene activation, or Face ID dismissal).
    func handleActiveSceneForNotificationBootstrap() {
        guard let deferredID = notificationBootstrap.deferredForActiveSceneSessionID else { return }
        let deferredLock = notificationBootstrap.deferredForActiveSceneAppLock
        notificationBootstrap.deferredForActiveSceneSessionID = nil
        notificationBootstrap.deferredForActiveSceneAppLock = nil
        guard let session = currentSession, session.id == deferredID else { return }
        _ = scheduleNotificationBootstrapIfNeeded(for: session, appLock: deferredLock)
    }

    /// Manually requests notification authorization (from Settings) and claims registration ownership
    /// ONLY after authorization is confirmed (`.authorized` or `.provisional`). If authorization is
    /// denied, cancelled, or revoked, any prior registration ownership is immediately cleared so
    /// cached or delayed tokens cannot be uploaded.
    @discardableResult
    func enableManualAPNsPushNotifications(
        for session: AccountSession,
        appLock: AppLockCoordinator? = nil
    ) async -> Bool {
        guard let deps = activeNotificationBootstrapDependencies() else {
            await session.store.enableAPNsPushNotifications()
            return false
        }
        let resolvedLock = appLock ?? appLockSecurityRegistration?.coordinator ?? .shared
        guard isEligibleForNotificationBootstrap(session: session, dependencies: deps),
              !resolvedLock.effectiveIsLocked else {
            return false
        }
        let granted = await deps.requestNotificationAuthorization()
        let authState = await deps.refreshAuthorizationStatus()
        guard isEligibleForNotificationBootstrap(session: session, dependencies: deps) else {
            return false
        }
        guard granted, authState == .authorized || authState == .provisional else {
            reconcileNotificationAuthorizationState(authState, for: session)
            return false
        }
        if resolvedLock.effectiveIsLocked {
            deferNotificationBootstrapUntilUnlock(for: session, appLock: resolvedLock)
            return false
        }
        claimRemoteRegistrationOwnership(for: session)
        deps.registerForRemoteNotificationsSilently()
        notificationBootstrap.silentlyRegisteredSessionID = session.id
        autoEnablePendingBadgeIfUnset(for: session, authorizationState: authState, appLock: resolvedLock)
        if let hex = deps.deviceTokenHex(), !hex.isEmpty {
            await deps.syncTokenToServer(session, hex)
        }
        return true
    }

    /// Reconciles active registration ownership when notification authorization status changes
    /// (for example, when the user revokes Notifications in System Settings).
    func reconcileNotificationAuthorizationState(
        _ authorizationState: APNsPushCenter.AuthorizationState,
        for session: AccountSession
    ) {
        switch authorizationState {
        case .authorized, .provisional:
            return
        case .denied, .notDetermined, .unknown:
            notificationBootstrap.clearRegistrationOwnership(matching: session.id)
            if notificationBootstrap.silentlyRegisteredSessionID == session.id {
                notificationBootstrap.silentlyRegisteredSessionID = nil
            }
        }
    }

    /// Authoritative account/ownership/lock gate for every APNs token upload — asynchronous OS
    /// callbacks (`handleReceivedAPNsDeviceToken`), cached-token syncs from `refreshWorkspaces()`,
    /// and queued retries inside `LiveActivityController`.
    ///
    /// Whenever system services (or injected bootstrap dependencies) are active, `session` MUST be
    /// unlocked, pass full bootstrap eligibility, and hold active `registrationOwnership` claimed
    /// after confirmed authorization before any APNs token may be uploaded.
    func allowsAPNsTokenSync(
        for session: AccountSession,
        appLock: AppLockCoordinator? = nil
    ) -> Bool {
        let (isAuthenticated, isDemoAccount) = Self.notificationBootstrapAccountFlags(for: session)
        guard currentSession === session,
              isAuthenticated,
              !isDemoAccount,
              session.taskScope.isActive else {
            return false
        }
        let resolvedLock = appLock ?? appLockSecurityRegistration?.coordinator ?? .shared
        guard !resolvedLock.effectiveIsLocked else {
            return false
        }
        guard let deps = activeNotificationBootstrapDependencies() else {
            return true
        }
        return isEligibleForNotificationBootstrap(session: session, dependencies: deps)
            && notificationBootstrap.registrationOwnership?.sessionID == session.id
    }

    /// If an otherwise eligible, registration-owning session paused APNs token sync because App Lock
    /// re-engaged, registers an unlock observer so cached tokens sync once unlocked.
    func deferAPNsSyncUntilUnlockIfLocked(
        for session: AccountSession,
        appLock: AppLockCoordinator? = nil
    ) {
        guard let deps = activeNotificationBootstrapDependencies(),
              isEligibleForNotificationBootstrap(session: session, dependencies: deps),
              notificationBootstrap.registrationOwnership?.sessionID == session.id else {
            return
        }
        let resolvedLock = appLock ?? appLockSecurityRegistration?.coordinator ?? .shared
        if resolvedLock.effectiveIsLocked {
            deferNotificationBootstrapUntilUnlock(for: session, appLock: resolvedLock)
        }
    }

    /// Receives an asynchronous OS APNs device token callback and syncs it ONLY when the active
    /// session is unlocked, eligible, and owns the active remote-notification registration.
    func handleReceivedAPNsDeviceToken(
        _ tokenHex: String,
        appLock: AppLockCoordinator? = nil
    ) async {
        guard !tokenHex.isEmpty,
              let deps = activeNotificationBootstrapDependencies(),
              let session = currentSession else {
            return
        }
        let resolvedLock = appLock ?? appLockSecurityRegistration?.coordinator ?? .shared
        if resolvedLock.effectiveIsLocked {
            deferAPNsSyncUntilUnlockIfLocked(for: session, appLock: resolvedLock)
            return
        }
        guard allowsAPNsTokenSync(for: session, appLock: resolvedLock) else {
            return
        }
        await deps.syncTokenToServer(session, tokenHex)
    }

    /// Automatically enables `pendingBadgeEnabled` when notifications are `.authorized`, `session`
    /// passes all bootstrap eligibility guards (including non-guest, non-demo, push-capable build,
    /// non-test process, and unlocked AppLock), and the user has never explicitly set
    /// `happyclaw.pending_badge_enabled.v1` (preserving explicit `false`).
    @discardableResult
    func autoEnablePendingBadgeIfUnset(
        for session: AccountSession,
        authorizationState: APNsPushCenter.AuthorizationState,
        appLock: AppLockCoordinator? = nil
    ) -> Bool {
        guard let deps = activeNotificationBootstrapDependencies(),
              isEligibleForNotificationBootstrap(session: session, dependencies: deps),
              !session.store.requestingBadgePermission else {
            return false
        }
        let resolvedLock = appLock ?? appLockSecurityRegistration?.coordinator ?? .shared
        guard !resolvedLock.effectiveIsLocked else {
            return false
        }
        let defaults = session.store.userDefaults
        let stored = HCNotificationAutoPromptPolicy.storedPendingBadgePreference(in: defaults)
        guard HCNotificationAutoPromptPolicy.shouldAutoEnablePendingBadge(
            authorizationState: authorizationState,
            storedPendingBadgePreference: stored
        ) else {
            return false
        }
        defaults.hcSetPref(true, for: PersistenceDefaultsKeys.pendingBadgeEnabled)
        session.store.pendingBadgeEnabled = true
        session.store.sharedData.pushController?.preferencesChanged()
        session.store.badgeRequestedCount = nil
        session.store.updateLocalBadge(count: session.store.pendingInboxCount)
        return true
    }

    // MARK: - Private

    private func activeNotificationBootstrapDependencies() -> HCNotificationBootstrapDependencies? {
        if let override = notificationBootstrap.dependenciesOverride {
            return override
        }
        guard wireSystemServices else { return nil }
        return .live
    }

    private func isEligibleForNotificationBootstrap(
        session: AccountSession,
        dependencies deps: HCNotificationBootstrapDependencies
    ) -> Bool {
        guard currentSession === session,
              !session.isClosed,
              session.state == .live,
              session.taskScope.isActive,
              !deps.isAutomatedTestProcess() else {
            return false
        }
        let (isAuthenticated, isDemoAccount) = Self.notificationBootstrapAccountFlags(for: session)
        return isAuthenticated
            && !isDemoAccount
            && deps.isBuildPushCapable()
            && deps.isNotificationCenterAvailable()
    }

    private static func notificationBootstrapAccountFlags(
        for session: AccountSession
    ) -> (isAuthenticated: Bool, isDemoAccount: Bool) {
        switch session.store.connectionState {
        case let .connected(demo):
            let hasNonGuestUser = session.store.currentUser.map { $0.role != "guest" } ?? false
            let isAuthenticated = !session.isClosed && session.state == .live && hasNonGuestUser
            let isDemoAccount = demo || session.isEphemeral || !session.store.persistsSessionState
            return (isAuthenticated, isDemoAccount)
        case .authenticating, .signedOut:
            let isDemoAccount = session.isEphemeral || !session.store.persistsSessionState
            return (false, isDemoAccount)
        }
    }

    private func claimRemoteRegistrationOwnership(for session: AccountSession) {
        if notificationBootstrap.registrationOwnership?.sessionID == session.id {
            return
        }
        notificationBootstrap.clearRegistrationOwnership()
        let sessionID = session.id
        let cancelHookToken = session.taskScope.registerCancellationHook { [weak self] in
            self?.notificationBootstrap.clearRegistrationOwnership(matching: sessionID)
        }
        notificationBootstrap.registrationOwnership = HCNotificationBootstrapState.RegistrationOwnership(
            sessionID: sessionID,
            taskScope: session.taskScope,
            cancelHookToken: cancelHookToken
        )
    }

    private func deferNotificationBootstrapUntilUnlock(
        for session: AccountSession,
        appLock: AppLockCoordinator
    ) {
        if let existing = notificationBootstrap.unlockObservation,
           existing.sessionID == session.id,
           existing.appLock === appLock {
            return
        }
        notificationBootstrap.clearUnlockObservation()

        let sessionID = session.id
        let observerToken = appLock.addUnlockObserver { [weak self, weak session, weak appLock] in
            guard let self else { return }
            self.notificationBootstrap.clearUnlockObservation(matching: sessionID)
            guard let session,
                  let appLock,
                  self.currentSession === session,
                  !session.isClosed,
                  session.taskScope.isActive,
                  !appLock.effectiveIsLocked else {
                return
            }
            _ = self.scheduleNotificationBootstrapIfNeeded(for: session, appLock: appLock)
        }
        let cancelHookToken = session.taskScope.registerCancellationHook { [weak self] in
            self?.notificationBootstrap.clearUnlockObservation(matching: sessionID)
        }
        notificationBootstrap.unlockObservation = HCNotificationBootstrapState.UnlockObservation(
            sessionID: sessionID,
            appLock: appLock,
            observerToken: observerToken,
            taskScope: session.taskScope,
            cancelHookToken: cancelHookToken
        )
    }

    private func runNotificationBootstrap(
        for session: AccountSession,
        appLock: AppLockCoordinator,
        dependencies deps: HCNotificationBootstrapDependencies
    ) async {
        guard isEligibleForNotificationBootstrap(session: session, dependencies: deps) else { return }
        if appLock.effectiveIsLocked {
            deferNotificationBootstrapUntilUnlock(for: session, appLock: appLock)
            return
        }

        let authState = await deps.refreshAuthorizationStatus()
        guard isEligibleForNotificationBootstrap(session: session, dependencies: deps) else { return }
        if appLock.effectiveIsLocked {
            deferNotificationBootstrapUntilUnlock(for: session, appLock: appLock)
            return
        }

        let (isAuthenticated, isDemoAccount) = Self.notificationBootstrapAccountFlags(for: session)
        let action = HCNotificationAutoPromptPolicy.decide(
            HCNotificationAutoPromptPolicy.Context(
                isAuthenticated: isAuthenticated,
                isDemoAccount: isDemoAccount,
                isAutomatedTestProcess: deps.isAutomatedTestProcess(),
                isBuildPushCapable: deps.isBuildPushCapable(),
                isNotificationCenterAvailable: deps.isNotificationCenterAvailable(),
                isAppLocked: false,
                authorizationState: authState,
                hasAutoPrompted: HCNotificationAutoPromptPolicy.hasAutoPrompted(in: session.store.userDefaults)
            )
        )

        switch action {
        case .skip:
            reconcileNotificationAuthorizationState(authState, for: session)
            return

        case .requestPermissionAndRegister:
            guard deps.isForegroundForPrompt(sceneRegistry) else {
                notificationBootstrap.deferredForActiveSceneSessionID = session.id
                notificationBootstrap.deferredForActiveSceneAppLock = appLock
                return
            }
            // Persist before prompting to guarantee at-most-once auto-prompt across re-entry or crashes.
            HCNotificationAutoPromptPolicy.markAutoPrompted(in: session.store.userDefaults)
            // Authorization is separated from remote-notification registration so a sign-out or
            // account switch while the system sheet is visible cannot trigger platform registration.
            let granted = await deps.requestNotificationAuthorization()
            guard isEligibleForNotificationBootstrap(session: session, dependencies: deps) else { return }
            if appLock.effectiveIsLocked {
                if granted {
                    deferNotificationBootstrapUntilUnlock(for: session, appLock: appLock)
                }
                return
            }
            if granted {
                claimRemoteRegistrationOwnership(for: session)
                deps.registerForRemoteNotificationsSilently()
                notificationBootstrap.silentlyRegisteredSessionID = session.id
                autoEnablePendingBadgeIfUnset(for: session, authorizationState: .authorized, appLock: appLock)
                if let hex = deps.deviceTokenHex(), !hex.isEmpty, session.store.registeredAPNsToken != hex {
                    await deps.syncTokenToServer(session, hex)
                }
            }

        case .registerAndSyncSilently:
            let cachedHex = deps.deviceTokenHex()
            // Retry platform APNs registration only when this session has not registered yet,
            // no device token has been delivered yet, or the previous OS registration failed;
            // server-side upload failures retry `syncTokenToServer` independently below.
            let needsRemoteRegister = notificationBootstrap.silentlyRegisteredSessionID != session.id
                || cachedHex == nil
                || deps.hasRemoteRegistrationError()
            claimRemoteRegistrationOwnership(for: session)
            if needsRemoteRegister {
                deps.registerForRemoteNotificationsSilently()
                notificationBootstrap.silentlyRegisteredSessionID = session.id
            }
            autoEnablePendingBadgeIfUnset(for: session, authorizationState: authState, appLock: appLock)
            if let hex = cachedHex, !hex.isEmpty, session.store.registeredAPNsToken != hex {
                await deps.syncTokenToServer(session, hex)
            }
        }
    }
}
