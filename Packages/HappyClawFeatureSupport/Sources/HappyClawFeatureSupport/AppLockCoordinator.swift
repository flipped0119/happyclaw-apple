import Foundation
import HappyClawCore
import HappyClawKit
import LocalAuthentication
import Observation
import SwiftUI

@MainActor
@Observable
public final class AppLockCoordinator {
    /// Result of a biometric / device passcode evaluation.
    public enum AuthOutcome: Sendable, Equatable {
        case succeeded
        case failed
        case unavailable(String)
    }

    public typealias Authenticator = @Sendable (String) async -> AuthOutcome
    public typealias ContextAuthenticator = @Sendable (String) async -> (AuthOutcome, HCAuthContextBox?)

    /// How long the app may stay in the background before returning requires authentication.
    public enum LockDelay: Int, CaseIterable, Sendable, Identifiable {
        case immediate = 0
        case oneMinute = 60
        case fiveMinutes = 300

        public var id: Int { rawValue }

        public var title: String {
            switch self {
            case .immediate: return "立即"
            case .oneMinute: return "1 分钟后"
            case .fiveMinutes: return "5 分钟后"
            }
        }
    }

    public static let shared: AppLockCoordinator = {
        #if DEBUG
        if let stub = debugLaunchStub() { return stub }
        #endif
        return AppLockCoordinator()
    }()

    public nonisolated static let didUnlockNotification = Notification.Name("happyclaw.apple.appLockDidUnlock")

    private static let enabledDefaultsKey = "happyclaw.apple.app_lock_enabled.v1"
    private static let delayDefaultsKey = "happyclaw.apple.app_lock_delay.v1"
    private static let migratedToKeychainDefaultsKey = "happyclaw.apple.app_lock_migrated_to_keychain.v1"

    public private(set) var isEnabled: Bool
    public private(set) var lockDelay: LockDelay
    public private(set) var isLocked: Bool = false {
        didSet {
            if oldValue && !isLocked {
                notifyDidUnlock()
            }
        }
    }
    public var isUnlocking: Bool = false
    public var lastError: String?
    public private(set) var lastMutationResult: AppLockMutationResult?
    public private(set) var pendingPersistenceIssues: [AppLockPersistenceIssue] = []
    public var hasPendingPersistenceConvergence: Bool { !pendingPersistenceIssues.isEmpty }
    private enum PendingConvergenceTarget { case enable, disable, delay(LockDelay) }
    @ObservationIgnored private var pendingConvergenceTarget: PendingConvergenceTarget?
    public typealias SecurityTransitionHandler = @MainActor (AppLockCoordinator, AppLockStateTransition) -> [AppLockPersistenceIssue]
    @ObservationIgnored private var securityTransitionObservers: [UUID: SecurityTransitionHandler] = [:]
    /// Windows that must show the privacy cover: on iOS every window that is not frontmost (app
    /// switcher, Control Center, system prompts), on macOS every window in the background. Kept
    /// per window, so one window leaving the foreground never covers another one that stays
    /// active (iPad Split View, Stage Manager, a second window on an external display).
    public private(set) var obscuredScenes: Set<UUID> = []
    /// The lock overlay may ask for authentication on its own once per lock. Face ID and the
    /// passcode sheet make the scene inactive and active again; without this, a cancelled or
    /// failed attempt would prompt again at once and the user could never stay on the lock
    /// screen. Retries after that go through the unlock button.
    @ObservationIgnored public private(set) var autoPromptPending: Bool = false

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let lockStateStore: any AppLockStateStoring
    @ObservationIgnored private let hasProtectedCredentialsProvider: @Sendable () -> Bool
    @ObservationIgnored private let contextAuthenticator: ContextAuthenticator
    @ObservationIgnored let now: @Sendable () -> ContinuousClock.Instant
    @ObservationIgnored private let wallNow: @Sendable () -> Date
    /// Most recently evaluated `LAContext` from interactive auth; cleared on lock/disable.
    @ObservationIgnored public private(set) var lastAuthenticatedContext: HCAuthContextBox?
    @ObservationIgnored private var lastActiveWallTime: Date?
    /// Tracks the last `HCAppLockState` written to `lockStateStore` so repeated scene transitions
    /// do not issue redundant Keychain writes on the main thread when nothing changed.
    @ObservationIgnored private var lastPersistedState: HCAppLockState?
    @ObservationIgnored private var scenePhases: [UUID: ScenePhase] = [:]
    @ObservationIgnored private(set) var autoUnlockTask: Task<Void, Never>?
    @ObservationIgnored var unlockDeparture: (instant: ContinuousClock.Instant, wall: Date)?
    @ObservationIgnored var backgroundedAt: ContinuousClock.Instant?
    @ObservationIgnored let graceWait: GraceWait
    @ObservationIgnored var graceTask: Task<Void, Never>?
    @ObservationIgnored var graceGeneration: UUID?
    @ObservationIgnored private var unlockObservers: [UUID: @MainActor () -> Void] = [:]
    @ObservationIgnored private var stateChangeObservers: [UUID: @MainActor (AppLockCoordinator) -> Void] = [:]

    /// Shared App Lock policy state persisted in the non-biometric Keychain lock-state item.
    public var persistedLockState: HCAppLockState {
        HCAppLockState(
            enabled: isEnabled,
            delaySeconds: lockDelay.rawValue,
            lastActiveAt: (isEnabled && !isLocked) ? lastActiveWallTime : nil
        )
    }

    public init(
        userDefaults: UserDefaults = .standard,
        lockStateStore: (any AppLockStateStoring)? = nil,
        authenticator: Authenticator? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now },
        graceWait: @escaping GraceWait = { try await Task.sleep(for: $0) },
        wallNow: @escaping @Sendable () -> Date = Date.init,
        hasProtectedCredentialsProvider: (@Sendable () -> Bool)? = nil,
        contextAuthenticator: ContextAuthenticator? = nil
    ) {
        self.userDefaults = userDefaults
        let resolvedStore: any AppLockStateStoring
        let isProductionDefaultStore: Bool
        if let lockStateStore {
            resolvedStore = lockStateStore
            isProductionDefaultStore = false
        } else if userDefaults === UserDefaults.standard {
            resolvedStore = KeychainAppLockStore.defaultAppStore()
            isProductionDefaultStore = true
        } else {
            resolvedStore = UserDefaultsBackedAppLockStore(defaults: userDefaults)
            isProductionDefaultStore = false
        }
        self.lockStateStore = resolvedStore
        if let hasProtectedCredentialsProvider {
            self.hasProtectedCredentialsProvider = hasProtectedCredentialsProvider
        } else if isProductionDefaultStore {
            self.hasProtectedCredentialsProvider = {
                KeychainStore().hasProtectedCredentials
                    || (KeychainStore.extensionStore()?.hasProtectedCredentials ?? false)
            }
        } else {
            self.hasProtectedCredentialsProvider = { false }
        }
        if let contextAuthenticator {
            self.contextAuthenticator = contextAuthenticator
        } else if let authenticator {
            self.contextAuthenticator = { reason in (await authenticator(reason), nil) }
        } else {
            self.contextAuthenticator = Self.defaultDeviceContextAuthenticator
        }
        self.now = now
        self.graceWait = graceWait
        self.wallNow = wallNow

        let defaultsEnabled = userDefaults.bool(forKey: Self.enabledDefaultsKey)
        let defaultsDelay = LockDelay(rawValue: userDefaults.integer(forKey: Self.delayDefaultsKey)) ?? .immediate
        let loaded = resolvedStore.loadWithStatus()
        if let stored = loaded.state {
            // A stale disabled mirror can be the only readable item after a partial enable.
            let protected = self.hasProtectedCredentialsProvider
            let restore = !stored.enabled && !loaded.isConverged
                && (protected() || userDefaults.bool(forKey: Self.migratedToKeychainDefaultsKey))
            let effectiveEnabled = stored.enabled || restore
            isEnabled = effectiveEnabled
            isLocked = effectiveEnabled
            autoPromptPending = effectiveEnabled
            lockDelay = restore ? .immediate : (LockDelay(rawValue: stored.delaySeconds) ?? .immediate)
            lastActiveWallTime = effectiveEnabled ? nil : stored.lastActiveAt
            if loaded.isConverged {
                lastPersistedState = stored
            } else {
                let issues = loaded.convergenceIssues.map(AppLockPersistenceIssue.init)
                lastPersistedState = nil
                pendingPersistenceIssues = issues
                pendingConvergenceTarget = effectiveEnabled ? .enable : .disable
                let result = AppLockMutationResult.partiallyPersisted(issues: issues)
                lastMutationResult = result
                lastError = result.userMessage
            }
            if loaded.isConverged || effectiveEnabled { syncDefaults(persistedLockState) }
        } else {
            // Missing after migration or with protected credentials: restore the strictest policy.
            let restore = self.hasProtectedCredentialsProvider() || userDefaults.bool(forKey: Self.migratedToKeychainDefaultsKey)
            let enabled = restore || defaultsEnabled
            isEnabled = enabled
            isLocked = enabled
            autoPromptPending = enabled
            lockDelay = restore ? .immediate : defaultsDelay
            if enabled { persistLockState() }
        }
    }

    deinit {
        autoUnlockTask?.cancel()
        autoUnlockTask = nil
        graceTask?.cancel()
    }

    public func lockIfEnabled() {
        guard isEnabled else { return }
        endGracePeriod()
        lastAuthenticatedContext = nil
        lastActiveWallTime = nil
        let wasLocked = isLocked
        isLocked = true
        autoPromptPending = true
        lastError = nil
        persistLockState()
        if !wasLocked { publishLockTransition() }
    }

    func publishLockTransition() {
        recordSecurityIssues(persistSecurity(.lock, enabled: true, locked: true, context: nil))
        notifyStateDidChange()
    }

    @discardableResult
    public func addUnlockObserver(_ handler: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        unlockObservers[id] = handler
        return id
    }

    public func removeUnlockObserver(_ id: UUID) {
        unlockObservers.removeValue(forKey: id)
    }

    @discardableResult
    public func addStateChangeObserver(_ handler: @escaping @MainActor (AppLockCoordinator) -> Void) -> UUID {
        let id = UUID()
        stateChangeObservers[id] = handler
        return id
    }

    @discardableResult
    public func addSecurityBridgeObserver(
        onPersistSecurity: @escaping SecurityTransitionHandler,
        onStateDidChange: @escaping @MainActor (AppLockCoordinator) -> Void
    ) -> UUID {
        let id = addStateChangeObserver(onStateDidChange)
        securityTransitionObservers[id] = onPersistSecurity
        return id
    }

    public func removeStateChangeObserver(_ id: UUID) {
        stateChangeObservers.removeValue(forKey: id)
        securityTransitionObservers.removeValue(forKey: id)
    }

    public func removeSecurityBridgeObserver(_ id: UUID) { removeStateChangeObserver(id) }

    private func persistSecurity(
        _ kind: AppLockStateTransition.Kind, enabled: Bool, locked: Bool, context: HCAuthContextBox?
    ) -> [AppLockPersistenceIssue] {
        let transition = AppLockStateTransition(kind: kind, targetEnabled: enabled, targetDelay: lockDelay,
                                                targetLocked: locked, authenticationContext: context)
        return Array(securityTransitionObservers.values).flatMap { $0(self, transition) }
    }

    /// Re-asserts authoritative Keychain state over UserDefaults so external tampering on macOS
    /// cannot silently disable App Lock or lengthen the grace period during a live session.
    /// Only writes back to Keychain when a deleted/tampered lock-state item must be restored.
    public func reconcilePersistedState() {
        let wasLocked = isLocked, previousDelay = lockDelay
        defer { finishReconcile(wasLocked: wasLocked, previousDelay: previousDelay) }
        let loaded = lockStateStore.loadWithStatus()
        if let stored = loaded.state {
            let restore = !stored.enabled && !loaded.isConverged && !isEnabled
                && (hasProtectedCredentialsProvider() || userDefaults.bool(forKey: Self.migratedToKeychainDefaultsKey))
            if stored.enabled || restore, !isEnabled {
                isEnabled = true
                lockDelay = restore ? .immediate : (LockDelay(rawValue: stored.delaySeconds) ?? .immediate)
                isLocked = true
                autoPromptPending = true
                lastAuthenticatedContext = nil
                lastActiveWallTime = nil
            } else if stored.enabled, isEnabled {
                let storedDelay = LockDelay(rawValue: stored.delaySeconds) ?? .immediate
                if storedDelay.rawValue < lockDelay.rawValue {
                    lockDelay = storedDelay
                }
            }
            if !loaded.isConverged {
                let existingCategories = Set(pendingPersistenceIssues.map(\.isSameDestinationCategory))
                let unseen = loaded.convergenceIssues.map(AppLockPersistenceIssue.init)
                    .filter { !existingCategories.contains($0.isSameDestinationCategory) }
                lastPersistedState = nil
                if !unseen.isEmpty { recordSecurityIssues(unseen) }
                if restore {
                    pendingConvergenceTarget = .enable
                    record(.partiallyPersisted(issues: pendingPersistenceIssues))
                    syncDefaults(persistedLockState)
                }
                if !isEnabled { return }
            } else if !hasPendingPersistenceConvergence {
                lastPersistedState = stored
            }
        } else if isEnabled || hasProtectedCredentialsProvider() || userDefaults.bool(forKey: Self.migratedToKeychainDefaultsKey) {
            // Fail-closed: Keychain lock-state item disappeared while App Lock was enabled,
            // migrated, or protected credentials still exist. Re-lock and re-persist strictly.
            if !isEnabled {
                lockDelay = .immediate
            }
            isEnabled = true
            isLocked = true
            autoPromptPending = true
            lastAuthenticatedContext = nil
            lastActiveWallTime = nil
            persistLockState(force: true)
            return
        }
        if userDefaults.bool(forKey: Self.enabledDefaultsKey) != isEnabled {
            userDefaults.set(isEnabled, forKey: Self.enabledDefaultsKey)
        }
        if userDefaults.integer(forKey: Self.delayDefaultsKey) != lockDelay.rawValue {
            userDefaults.set(lockDelay.rawValue, forKey: Self.delayDefaultsKey)
        }
    }

    private func syncDefaults(_ state: HCAppLockState) {
        if userDefaults.bool(forKey: Self.migratedToKeychainDefaultsKey) != state.enabled {
            userDefaults.set(state.enabled, forKey: Self.migratedToKeychainDefaultsKey)
        }
        if userDefaults.bool(forKey: Self.enabledDefaultsKey) != state.enabled {
            userDefaults.set(state.enabled, forKey: Self.enabledDefaultsKey)
        }
        if userDefaults.integer(forKey: Self.delayDefaultsKey) != state.delaySeconds {
            userDefaults.set(state.delaySeconds, forKey: Self.delayDefaultsKey)
        }
    }

    private func persistLockState(force: Bool = false, target: HCAppLockState? = nil) {
        let state = target ?? persistedLockState
        guard force || lastPersistedState != state else { return }
        let result = lockStateStore.saveWithResult(state)
        if result == .persisted {
            if !hasPendingPersistenceConvergence { lastPersistedState = state }
            syncDefaults(state)
        } else {
            recordSecurityIssues(result.persistenceIssues)
        }
    }

    private var outstandingCredentialIssues: [AppLockPersistenceIssue] {
        pendingPersistenceIssues.filter {
            switch $0 {
            case .primaryCredentialProtectionFailed, .extensionCredentialSyncFailed: true
            default: false
            }
        }
    }

    private static func mergingIssues(
        _ lhs: [AppLockPersistenceIssue], _ rhs: [AppLockPersistenceIssue]
    ) -> [AppLockPersistenceIssue] {
        var result = lhs
        for issue in rhs where !result.contains(issue) { result.append(issue) }
        return result
    }

    private func recordSecurityIssues(_ issues: [AppLockPersistenceIssue]) {
        guard !issues.isEmpty else { return }
        lastPersistedState = nil
        pendingConvergenceTarget = pendingConvergenceTarget ?? .enable
        for issue in issues where !pendingPersistenceIssues.contains(issue) { pendingPersistenceIssues.append(issue) }
        lastError = AppLockMutationResult.partiallyPersisted(issues: pendingPersistenceIssues).userMessage
    }

    @discardableResult
    private func record(_ result: AppLockMutationResult) -> AppLockMutationResult {
        lastMutationResult = result
        lastError = result.userMessage
        return result
    }

    private func finish(
        _ state: HCAppLockState, _ target: PendingConvergenceTarget, _ issues: [AppLockPersistenceIssue], failed: Bool = false
    ) -> AppLockMutationResult {
        record(settle(state, target, issues, failed: failed))
    }

    private func settle(
        _ state: HCAppLockState, _ target: PendingConvergenceTarget, _ issues: [AppLockPersistenceIssue], failed: Bool
    ) -> AppLockMutationResult {
        lastPersistedState = issues.isEmpty ? state : nil
        pendingPersistenceIssues = issues
        pendingConvergenceTarget = issues.isEmpty ? nil : target
        if failed { return .failed(reason: .persistenceFailed(issues)) }
        if !issues.isEmpty { return .partiallyPersisted(issues: issues) }
        syncDefaults(state)
        return .persisted
    }

    private func notifyDidUnlock() {
        NotificationCenter.default.post(name: Self.didUnlockNotification, object: self)
        for handler in Array(unlockObservers.values) { handler() }
    }

    private func notifyStateDidChange() {
        for handler in Array(stateChangeObservers.values) { handler(self) }
    }

    @discardableResult
    public func retryPendingConvergence() async -> AppLockMutationResult {
        switch pendingConvergenceTarget {
        case .enable: await updateEnabled(true)
        case .disable: await updateEnabled(false)
        case .delay(let delay): await updateLockDelay(delay)
        case nil: record(.persisted)
        }
    }

    @discardableResult
    public func setLockDelay(_ delay: LockDelay) async -> Bool {
        await updateLockDelay(delay).isPersisted
    }

    @discardableResult
    public func updateLockDelay(_ delay: LockDelay) async -> AppLockMutationResult {
        guard !isUnlocking else { return record(.failed(reason: .busy)) }
        if delay == lockDelay, !hasPendingPersistenceConvergence, lastPersistedState?.delaySeconds == delay.rawValue {
            return record(.persisted)
        }
        if isEnabled, delay.rawValue > lockDelay.rawValue {
            isUnlocking = true
            lastError = nil
            defer {
                isUnlocking = false
                requestAutoUnlock()
            }
            let (outcome, context) = await contextAuthenticator("验证身份以延长 HappyClaw 应用锁的等待时间")
            switch outcome {
            case .succeeded:
                if !isLocked { lastAuthenticatedContext = context ?? lastAuthenticatedContext }
            case .unavailable(let reason): return record(.failed(reason: .authenticationUnavailable(reason)))
            case .failed: return record(.failed(reason: .authenticationFailed))
            }
        }
        let state = HCAppLockState(enabled: isEnabled, delaySeconds: delay.rawValue,
                                   lastActiveAt: isEnabled && !isLocked ? lastActiveWallTime : nil)
        let save = lockStateStore.saveWithResult(state)
        let credentialIssues = outstandingCredentialIssues
        if case .failed = save {
            return finish(state, .delay(delay), Self.mergingIssues(save.persistenceIssues, credentialIssues), failed: true)
        }
        lockDelay = delay
        // A delay-only write cannot certify an earlier credential migration.
        var issues = save.persistenceIssues
        if !credentialIssues.isEmpty {
            let resolved = isLocked ? credentialIssues : persistSecurity(
                .changeDelay, enabled: isEnabled, locked: false, context: lastAuthenticatedContext
            )
            issues = Self.mergingIssues(issues, resolved)
        }
        let result = finish(state, .delay(delay), issues)
        if !scheduleGraceExpiration() { notifyStateDidChange() }
        return result
    }

    // MARK: Scene lifecycle

    public func isSceneObscured(_ scene: UUID) -> Bool {
        obscuredScenes.contains(scene)
    }

    /// A window showing the lock gate changed phase. The grace period starts only when the last
    /// foreground window leaves the foreground, and is checked when a window becomes active again.
    /// The lock decision comes before the window's cover is lifted, so a window never shows
    /// content for a frame before the lock covers it.
    public func sceneDidChangePhase(_ scene: UUID, to phase: ScenePhase) {
        // Each reconcile is several synchronous Keychain reads. With App Lock off, only a
        // window becoming active needs the fail-closed check (another process may have turned
        // the lock on); `.inactive` / `.background` transitions skip it (RFC-0003 P1-1).
        if isEnabled || phase == .active {
            reconcilePersistedState()
        }
        let previousPhase = scenePhases[scene]
        let wasForeground = hasForegroundScene
        scenePhases[scene] = phase
        if phase == .active { unlockDeparture = nil }
        guard isEnabled else {
            endGracePeriod()
            obscuredScenes.removeAll()
            return
        }
        if wasForeground, !hasForegroundScene {
            appDidEnterBackground()
        }
        if phase == .active, let since = backgroundedAt {
            endGracePeriod()
            if now() - since >= .seconds(lockDelay.rawValue) {
                lockIfEnabled()
            } else if !isLocked {
                lastActiveWallTime = wallNow()
                persistLockState()
            }
        } else if phase == .active, !isLocked, previousPhase != .active {
            // For `.immediate` delay, extensions always require auth regardless of `lastActiveAt`,
            // so skip redundant main-thread Keychain writes on routine window activations.
            if lockDelay != .immediate {
                lastActiveWallTime = wallNow()
                persistLockState()
            }
        }
        if Self.coversWindow(in: phase) {
            obscuredScenes.insert(scene)
        } else {
            obscuredScenes.remove(scene)
        }
    }

    /// Lock state as an external entry point (App Intent, deep link, notification tap) must see it.
    ///
    /// Such entries can run before any window reports `.active`, so the grace period that
    /// `sceneDidChangePhase` would evaluate may already have run out while `isLocked` is still
    /// false. This settles that first: if the app has been in the background for at least the
    /// lock delay, it locks now. Returns the effective lock state.
    @discardableResult
    public func refreshForExternalEntry() -> Bool {
        reconcilePersistedState()
        guard isEnabled else { return false }
        if !isLocked, let since = backgroundedAt, now() - since >= .seconds(lockDelay.rawValue) {
            lockIfEnabled()
        }
        return isLocked
    }

    /// `isLocked` after settling an expired grace period; see `refreshForExternalEntry()`.
    public var effectiveIsLocked: Bool { refreshForExternalEntry() }

    /// A window went away (closed, or its scene disconnected).
    public func sceneDidDisconnect(_ scene: UUID) {
        let wasForeground = hasForegroundScene
        guard scenePhases.removeValue(forKey: scene) != nil else { return }
        obscuredScenes.remove(scene)
        guard isEnabled else { return }
        if wasForeground, !hasForegroundScene {
            appDidEnterBackground()
        }
    }

    private var hasForegroundScene: Bool {
        scenePhases.values.contains { $0 != .background }
    }

    private func appDidEnterBackground() {
        autoUnlockTask?.cancel()
        autoUnlockTask = nil
        if isLocked, isUnlocking, unlockDeparture == nil { unlockDeparture = (now(), wallNow()) }
        if lockDelay == .immediate {
            lockIfEnabled()
        } else if isLocked {
            // Still locked from before: coming back may prompt once more.
            autoPromptPending = true
            lastActiveWallTime = nil
            persistLockState()
        } else {
            // A brief inactive phase must not renew the extension's wall-clock grace.
            guard backgroundedAt == nil else { return }
            backgroundedAt = now()
            guard !scheduleGraceExpiration() else { return }
            lastActiveWallTime = wallNow()
            persistLockState()
            notifyStateDidChange()
        }
    }

    /// iOS covers a window as soon as it stops being frontmost (`.inactive`); on macOS `.inactive`
    /// only means another window has focus, so only a background window is covered there.
    ///
    /// On iOS this is deliberate even for short interruptions — a permission alert, Control Centre,
    /// the Face ID sheet itself: `.inactive` is also the state the app switcher shows live, and
    /// nothing distinguishes the two. Applies only while App Lock is enabled.
    private static func coversWindow(in phase: ScenePhase) -> Bool {
        #if os(iOS)
        return phase != .active
        #else
        return phase == .background
        #endif
    }

    @discardableResult
    public func setEnabled(_ nextEnabled: Bool) async -> Bool {
        await updateEnabled(nextEnabled).isPersisted
    }

    @discardableResult
    public func updateEnabled(_ nextEnabled: Bool) async -> AppLockMutationResult {
        guard !isUnlocking else { return record(.failed(reason: .busy)) }
        if nextEnabled {
            if isEnabled, !hasPendingPersistenceConvergence, lastPersistedState?.enabled == true,
               lastPersistedState?.delaySeconds == lockDelay.rawValue { return record(.persisted) }
        } else {
            reconcilePersistedState()
            if !isEnabled, !isLocked, !hasPendingPersistenceConvergence, lastPersistedState?.enabled != true {
                return record(.persisted)
            }
        }
        isUnlocking = true
        lastError = nil
        defer { isUnlocking = false }
        let action = nextEnabled ? "开启" : "关闭"
        let (outcome, context) = await contextAuthenticator("验证身份以\(action) HappyClaw 应用锁")
        switch outcome {
        case .failed: return record(.failed(reason: .authenticationFailed))
        case .unavailable(let reason):
            if nextEnabled { return record(.failed(reason: .authenticationUnavailable(reason))) }
            return disable(context: nil, unavailable: reason)
        case .succeeded:
            if !nextEnabled { return disable(context: context) }
        }

        let activeAt: Date? = isLocked ? nil : wallNow()
        let state = HCAppLockState(enabled: true, delaySeconds: lockDelay.rawValue, lastActiveAt: activeAt)
        let save = lockStateStore.saveWithResult(state)
        let priorCredentialIssues = outstandingCredentialIssues
        if case .failed = save {
            return finish(state, .enable, Self.mergingIssues(save.persistenceIssues, priorCredentialIssues), failed: true)
        }
        isEnabled = true
        if !isLocked { lastAuthenticatedContext = context }
        lastActiveWallTime = activeAt
        syncDefaults(state)
        // Retrying enable while locked without an evaluated auth context cannot certify earlier
        // credential sync failures; retain them until an authenticated sync succeeds.
        let securityIssues: [AppLockPersistenceIssue]
        if isLocked, context == nil, !priorCredentialIssues.isEmpty {
            securityIssues = priorCredentialIssues
        } else {
            securityIssues = persistSecurity(.enable, enabled: true, locked: isLocked, context: context)
        }
        let issues = Self.mergingIssues(save.persistenceIssues, securityIssues)
        notifyStateDidChange()
        return finish(state, .enable, issues)
    }

    @discardableResult
    private func disable(context: HCAuthContextBox?, unavailable: String? = nil) -> AppLockMutationResult {
        unlockDeparture = nil
        let state = HCAppLockState(enabled: false, delaySeconds: lockDelay.rawValue)
        if let unavailable {
            // A removed passcode must never trap the user, even if the stores are unavailable.
            let save = lockStateStore.saveWithResult(state)
            let failed: Bool = if case .failed = save { true } else { false }
            let securityIssues = persistSecurity(.disable, enabled: false, locked: false, context: nil)
            let issues = Self.mergingIssues(save.persistenceIssues, securityIssues)
            let result = settle(state, .disable, issues, failed: failed)
            lastError = result.userMessage
            isEnabled = false
            endGracePeriod()
            lastActiveWallTime = nil
            lastAuthenticatedContext = nil
            isLocked = false
            notifyStateDidChange()
            if result.isPersisted { lastError = "\(unavailable)，已自动关闭应用锁" }
            lastMutationResult = result
            return result
        }

        // Crash-safe commit order: downgrade credentials BEFORE writing `enabled: false` to lock-state
        // stores so any crash or credential error leaves the persisted lock policy fail-closed.
        let securityIssues = persistSecurity(.disable, enabled: false, locked: false, context: context)
        if !securityIssues.isEmpty {
            return finish(state, .disable, securityIssues)
        }

        let save = lockStateStore.saveWithResult(state)
        guard save == .persisted else {
            let failed: Bool = if case .failed = save { true } else { false }
            var issues = save.persistenceIssues
            if !failed {
                let restore = lockStateStore.saveWithResult(persistedLockState)
                issues = Self.mergingIssues(issues, restore.persistenceIssues)
            }
            // Compensate credentials back to protected since the lock policy remains enabled.
            let rollbackIssues = persistSecurity(.enable, enabled: true, locked: false, context: context)
            issues = Self.mergingIssues(issues, rollbackIssues)
            return finish(state, .disable, issues, failed: failed)
        }

        let result = settle(state, .disable, [], failed: false)
        lastError = nil
        isEnabled = false
        endGracePeriod()
        lastActiveWallTime = nil
        lastAuthenticatedContext = context
        isLocked = false
        notifyStateDidChange()
        lastAuthenticatedContext = nil
        lastMutationResult = result
        return result
    }

    /// A window may leave between scheduling the overlay prompt and running it.
    public func requestAutoUnlock() {
        guard !Task.isCancelled, scenePhases.values.contains(.active), autoPromptPending,
              isLocked, !isUnlocking, autoUnlockTask == nil else { return }
        autoUnlockTask = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
            // Background cancellation may already have made room for a newer task.
            defer { if !Task.isCancelled { self.autoUnlockTask = nil } }
            guard self.scenePhases.values.contains(.active) else { return }
            await self.autoUnlockIfPending()
        }
    }

    /// The overlay's automatic attempt: runs at most once per lock (see `autoPromptPending`).
    public func autoUnlockIfPending() async {
        guard autoPromptPending, isLocked, !isUnlocking else { return }
        autoPromptPending = false
        await unlock()
    }

    public func unlock() async {
        guard isLocked, !isUnlocking else { return }
        unlockDeparture = nil
        isUnlocking = true
        lastError = nil
        defer {
            unlockDeparture = nil
            isUnlocking = false
        }

        let (outcome, context) = await contextAuthenticator("验证身份以解锁 HappyClaw")
        switch outcome {
        case .succeeded:
            guard prepareGraceForUnlock(hasActiveScene: scenePhases.values.contains(.active)) else { return }
            lastAuthenticatedContext = context
            lastActiveWallTime = unlockDeparture?.wall ?? wallNow()
            persistLockState(target: HCAppLockState(enabled: isEnabled, delaySeconds: lockDelay.rawValue,
                                                   lastActiveAt: lastActiveWallTime))
            recordSecurityIssues(persistSecurity(.unlock, enabled: isEnabled, locked: false, context: context))
            isLocked = false
            if !scheduleGraceExpiration() { notifyStateDidChange() }
        case let .unavailable(reason):
            disable(context: nil, unavailable: reason)
        case .failed:
            lastError = "验证未通过，请重试"
        }
    }

    #if DEBUG
    /// Debug builds only: `--demo-app-lock` starts with App Lock enabled and a stub authenticator
    /// so UI tests can exercise lock and unlock without Face ID. `--demo-app-lock=fail` rejects.
    private static func debugLaunchStub() -> AppLockCoordinator? {
        let args = ProcessInfo.processInfo.arguments
        guard let arg = args.first(where: { $0 == "--demo-app-lock" || $0.hasPrefix("--demo-app-lock=") }) else {
            return nil
        }
        let suite = "happyclaw.apple.demo.app_lock"
        guard let defaults = UserDefaults(suiteName: suite) else { return nil }
        defaults.removePersistentDomain(forName: suite)
        defaults.set(true, forKey: enabledDefaultsKey)
        let rejects = arg == "--demo-app-lock=fail"
        return AppLockCoordinator(userDefaults: defaults, authenticator: { _ in
            try? await Task.sleep(for: .milliseconds(300))
            return rejects ? .failed : .succeeded
        })
    }
    #endif

    private nonisolated static func defaultDeviceContextAuthenticator(reason: String) async -> (AuthOutcome, HCAuthContextBox?) {
        let context = LAContext()
        context.localizedCancelTitle = "取消"
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            return (Self.mapLocalAuthenticationError(policyError), nil)
        }

        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return ok ? (.succeeded, HCAuthContextBox(context)) : (.failed, nil)
        } catch {
            return (Self.mapLocalAuthenticationError(error as NSError), nil)
        }
    }

    /// Strict fail-closed LocalAuthentication error mapper for `.deviceOwnerAuthentication`.
    /// ONLY `LAError.passcodeNotSet` (verified in `LAErrorDomain`) indicates the device genuinely has
    /// no credentials configured and maps to `.unavailable`. Every other error (biometry unavailable/
    /// locked out, user cancel, invalid context, unknown or future OS codes) fails closed as `.failed`
    /// so transient errors can never silently disarm App Lock.
    public nonisolated static func mapLocalAuthenticationError(_ error: NSError?) -> AuthOutcome {
        guard let error, error.domain == LAErrorDomain else {
            return .failed
        }
        guard let code = LAError.Code(rawValue: error.code) else {
            return .failed
        }
        switch code {
        case .passcodeNotSet:
            return .unavailable("当前设备未设置解锁密码，无法启用应用锁")
        default:
            return .failed
        }
    }
}
