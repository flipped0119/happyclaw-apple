import Foundation
import HappyClawCore
import HappyClawKit
import LocalAuthentication
import Observation
import SwiftUI

/// Optional biometric App Lock (Face ID / Touch ID / Passcode) modeled after
/// Hermex `AppLock.swift` (MIT). Disabled by default; when enabled in Settings,
/// locks ALL app windows (including macOS Settings `⌘,`) until authenticated.
/// Disabling App Lock requires passing device owner authentication first so no
/// window or shortcut can silently bypass an active lock.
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
    typealias ContextAuthenticator = @Sendable (String) async -> (AuthOutcome, HCAuthContextBox?)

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
    public var isLocked: Bool = false {
        didSet {
            if oldValue && !isLocked {
                notifyDidUnlock()
            }
        }
    }
    public var isUnlocking: Bool = false
    public var lastError: String?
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
    @ObservationIgnored private let now: @Sendable () -> ContinuousClock.Instant
    @ObservationIgnored private let wallNow: @Sendable () -> Date
    /// Most recently evaluated `LAContext` from interactive auth; cleared on lock/disable.
    @ObservationIgnored public private(set) var lastAuthenticatedContext: HCAuthContextBox?
    @ObservationIgnored private var lastActiveWallTime: Date?
    /// Tracks the last `HCAppLockState` written to `lockStateStore` so repeated scene transitions
    /// do not issue redundant Keychain writes on the main thread when nothing changed.
    @ObservationIgnored private var lastPersistedState: HCAppLockState?
    @ObservationIgnored private var scenePhases: [UUID: ScenePhase] = [:]
    @ObservationIgnored private var autoUnlockTask: Task<Void, Never>?
    @ObservationIgnored private var backgroundedAt: ContinuousClock.Instant?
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
        wallNow: @escaping @Sendable () -> Date = Date.init,
        hasProtectedCredentialsProvider: (@Sendable () -> Bool)? = nil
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
        if let authenticator {
            self.contextAuthenticator = { reason in (await authenticator(reason), nil) }
        } else {
            self.contextAuthenticator = Self.defaultDeviceContextAuthenticator
        }
        self.now = now
        self.wallNow = wallNow

        let defaultsEnabled = userDefaults.bool(forKey: Self.enabledDefaultsKey)
        let defaultsDelay = LockDelay(rawValue: userDefaults.integer(forKey: Self.delayDefaultsKey)) ?? .immediate
        if let stored = resolvedStore.load() {
            // Keychain lock-state item is authoritative (5.11): tampered UserDefaults values
            // cannot disable App Lock or relax the grace delay.
            let authoritativeEnabled = stored.enabled
            let authoritativeDelay = LockDelay(rawValue: stored.delaySeconds) ?? .immediate
            self.isEnabled = authoritativeEnabled
            self.isLocked = authoritativeEnabled
            self.autoPromptPending = authoritativeEnabled
            self.lockDelay = authoritativeDelay
            self.lastActiveWallTime = authoritativeEnabled ? nil : stored.lastActiveAt
            self.lastPersistedState = stored
            if authoritativeEnabled, !userDefaults.bool(forKey: Self.migratedToKeychainDefaultsKey) {
                userDefaults.set(true, forKey: Self.migratedToKeychainDefaultsKey)
            }
            if defaultsEnabled != authoritativeEnabled {
                userDefaults.set(authoritativeEnabled, forKey: Self.enabledDefaultsKey)
            }
            if defaultsDelay != authoritativeDelay {
                userDefaults.set(authoritativeDelay.rawValue, forKey: Self.delayDefaultsKey)
            }
        } else {
            // Fail-closed (5.11): if the Keychain lock-state item was externally deleted (e.g.
            // `security delete-generic-password` on macOS) while protected credentials remain or
            // the app already migrated App Lock into Keychain, keep App Lock enabled and locked
            // rather than trusting a tampered `UserDefaults == false`.
            let hasProtected = self.hasProtectedCredentialsProvider()
            let wasMigrated = userDefaults.bool(forKey: Self.migratedToKeychainDefaultsKey)
            if hasProtected || wasMigrated {
                self.isEnabled = true
                self.isLocked = true
                self.autoPromptPending = true
                self.lockDelay = .immediate
                self.lastActiveWallTime = nil
                let restoredState = HCAppLockState(enabled: true, delaySeconds: LockDelay.immediate.rawValue, lastActiveAt: nil)
                if (try? resolvedStore.save(restoredState)) != nil {
                    self.lastPersistedState = restoredState
                }
                if !wasMigrated {
                    userDefaults.set(true, forKey: Self.migratedToKeychainDefaultsKey)
                }
                if !defaultsEnabled {
                    userDefaults.set(true, forKey: Self.enabledDefaultsKey)
                }
                if defaultsDelay != .immediate {
                    userDefaults.set(LockDelay.immediate.rawValue, forKey: Self.delayDefaultsKey)
                }
            } else {
                // One-time upgrade migration from pre-#115 UserDefaults-only storage into Keychain.
                self.isEnabled = defaultsEnabled
                self.isLocked = defaultsEnabled
                self.autoPromptPending = defaultsEnabled
                self.lockDelay = defaultsDelay
                self.lastActiveWallTime = nil
                if defaultsEnabled {
                    let initialState = HCAppLockState(enabled: true, delaySeconds: defaultsDelay.rawValue, lastActiveAt: nil)
                    if (try? resolvedStore.save(initialState)) != nil {
                        self.lastPersistedState = initialState
                        userDefaults.set(true, forKey: Self.migratedToKeychainDefaultsKey)
                    }
                }
            }
        }
    }

    public func lockIfEnabled() {
        guard isEnabled else { return }
        lastAuthenticatedContext = nil
        lastActiveWallTime = nil
        let wasLocked = isLocked
        isLocked = true
        autoPromptPending = true
        lastError = nil
        persistLockState()
        if !wasLocked { notifyStateDidChange() }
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

    public func removeStateChangeObserver(_ id: UUID) {
        stateChangeObservers.removeValue(forKey: id)
    }

    /// Re-asserts authoritative Keychain state over UserDefaults so external tampering on macOS
    /// cannot silently disable App Lock or lengthen the grace period during a live session.
    /// Only writes back to Keychain when a deleted/tampered lock-state item must be restored.
    public func reconcilePersistedState() {
        if let stored = lockStateStore.load() {
            if stored.enabled, !isEnabled {
                isEnabled = true
                lockDelay = LockDelay(rawValue: stored.delaySeconds) ?? .immediate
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
            lastPersistedState = stored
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

    private func persistLockState(force: Bool = false) {
        let state = persistedLockState
        if force || lastPersistedState != state {
            do {
                try lockStateStore.save(state)
                lastPersistedState = state
                let migratedFlag = state.enabled
                if userDefaults.bool(forKey: Self.migratedToKeychainDefaultsKey) != migratedFlag {
                    userDefaults.set(migratedFlag, forKey: Self.migratedToKeychainDefaultsKey)
                }
            } catch {
                lastPersistedState = nil
            }
        }
        if userDefaults.bool(forKey: Self.enabledDefaultsKey) != state.enabled {
            userDefaults.set(state.enabled, forKey: Self.enabledDefaultsKey)
        }
        if userDefaults.integer(forKey: Self.delayDefaultsKey) != state.delaySeconds {
            userDefaults.set(state.delaySeconds, forKey: Self.delayDefaultsKey)
        }
    }

    private func notifyDidUnlock() {
        NotificationCenter.default.post(name: Self.didUnlockNotification, object: self)
        for handler in Array(unlockObservers.values) { handler() }
    }

    private func notifyStateDidChange() {
        for handler in Array(stateChangeObservers.values) { handler(self) }
    }

    /// Shortening the delay needs no authentication; lengthening it does, since it weakens an
    /// active lock. A failed or unavailable authentication keeps the previous delay.
    @discardableResult
    public func setLockDelay(_ delay: LockDelay) async -> Bool {
        guard delay != lockDelay else { return true }
        if isEnabled, delay.rawValue > lockDelay.rawValue {
            guard !isUnlocking else { return false }
            isUnlocking = true
            lastError = nil
            defer {
                isUnlocking = false
                resumeAutoUnlockIfNeeded()
            }
            let (outcome, context) = await contextAuthenticator("验证身份以延长 HappyClaw 应用锁的等待时间")
            switch outcome {
            case .succeeded:
                lastAuthenticatedContext = context ?? lastAuthenticatedContext
            case let .unavailable(reason):
                lastError = reason
                return false
            case .failed:
                lastError = "验证未通过，保持原来的等待时间"
                return false
            }
        }
        lockDelay = delay
        persistLockState()
        notifyStateDidChange()
        return true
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
        guard isEnabled else {
            backgroundedAt = nil
            obscuredScenes.removeAll()
            return
        }
        if wasForeground, !hasForegroundScene {
            appDidEnterBackground()
        }
        if phase == .active, let since = backgroundedAt {
            backgroundedAt = nil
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

    /// Locks right away when no grace period is set, so the app-switcher snapshot and the first
    /// frame after returning never show content.
    private func appDidEnterBackground() {
        if backgroundedAt == nil { backgroundedAt = now() }
        if lockDelay == .immediate {
            lockIfEnabled()
        } else if isLocked {
            // Still locked from before: coming back may prompt once more.
            autoPromptPending = true
            lastActiveWallTime = nil
            persistLockState()
        } else {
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

    /// Requires live device owner authentication BOTH before enabling (prevents locking out devices
    /// without a passcode/biometrics) and before disabling (blocks silently clearing an active lock).
    /// If device authentication is no longer available on the device (e.g., passcode removed),
    /// disabling / unlocking gracefully disarms App Lock so the user is never permanently locked out.
    @discardableResult
    public func setEnabled(_ nextEnabled: Bool) async -> Bool {
        guard !isUnlocking else { return false }

        if nextEnabled {
            guard !isEnabled else { return true }
            isUnlocking = true
            lastError = nil
            defer { isUnlocking = false }

            let (outcome, context) = await contextAuthenticator("验证身份以开启 HappyClaw 应用锁")
            switch outcome {
            case .succeeded:
                isEnabled = true
                lastAuthenticatedContext = context
                lastActiveWallTime = wallNow()
                lastError = nil
                persistLockState()
                notifyStateDidChange()
                return true
            case let .unavailable(reason):
                lastError = reason
                return false
            case .failed:
                lastError = "验证未通过，未开启应用锁"
                return false
            }
        }

        reconcilePersistedState()
        guard isEnabled else { return true }
        isUnlocking = true
        lastError = nil
        defer { isUnlocking = false }

        let (outcome, context) = await contextAuthenticator("验证身份以关闭 HappyClaw 应用锁")
        switch outcome {
        case .succeeded:
            isEnabled = false
            isLocked = false
            lastAuthenticatedContext = context
            lastActiveWallTime = nil
            lastError = nil
            persistLockState()
            notifyStateDidChange()
            lastAuthenticatedContext = nil
            return true
        case let .unavailable(reason):
            // Device no longer has passcode/biometrics configured: disarm to avoid permanent lockout.
            isEnabled = false
            isLocked = false
            lastAuthenticatedContext = nil
            lastActiveWallTime = nil
            lastError = "\(reason)，已自动关闭应用锁"
            persistLockState()
            notifyStateDidChange()
            return true
        case .failed:
            lastError = "验证未通过，应用锁保持开启"
            return false
        }
    }

    /// The app may have locked while another authentication held `isUnlocking` (it went to the
    /// background in the middle of it); the overlay's request was turned away then, and the scene
    /// phase will not change again to repeat it. Ask now, if a window is frontmost.
    private func resumeAutoUnlockIfNeeded() {
        guard scenePhases.values.contains(.active) else { return }
        requestAutoUnlock()
    }

    /// Starts the overlay's automatic attempt in a task the coordinator owns (see `autoUnlockTask`).
    public func requestAutoUnlock() {
        guard autoPromptPending, isLocked, !isUnlocking, autoUnlockTask == nil else { return }
        autoUnlockTask = Task { [weak self] in
            await self?.autoUnlockIfPending()
            self?.autoUnlockTask = nil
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
        isUnlocking = true
        lastError = nil
        defer { isUnlocking = false }

        let (outcome, context) = await contextAuthenticator("验证身份以解锁 HappyClaw")
        switch outcome {
        case .succeeded:
            lastAuthenticatedContext = context
            lastActiveWallTime = wallNow()
            isLocked = false
            lastError = nil
            persistLockState()
            notifyStateDidChange()
        case let .unavailable(reason):
            // Never trap the user behind an un-dismissible lock screen when the OS has no credentials.
            isEnabled = false
            isLocked = false
            lastAuthenticatedContext = nil
            lastActiveWallTime = nil
            lastError = "\(reason)，已自动解除应用锁"
            persistLockState()
            notifyStateDidChange()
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
