import Foundation
import LocalAuthentication
import Observation
import SwiftUI
import HappyClawDesignSystem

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

    private static let enabledDefaultsKey = "happyclaw.apple.app_lock_enabled.v1"
    private static let delayDefaultsKey = "happyclaw.apple.app_lock_delay.v1"

    public private(set) var isEnabled: Bool
    public private(set) var lockDelay: LockDelay
    public var isLocked: Bool = false
    public var isUnlocking: Bool = false
    public var lastError: String?
    /// Privacy cover: the app is not frontmost (app switcher, Control Center, system prompts) or is
    /// in the background inside the grace period. Hides content without requiring authentication.
    public private(set) var isObscured: Bool = false
    /// The lock overlay may ask for authentication on its own once per lock. Face ID and the
    /// passcode sheet make the scene inactive and active again; without this, a cancelled or
    /// failed attempt would prompt again at once and the user could never stay on the lock
    /// screen. Retries after that go through the unlock button.
    @ObservationIgnored public private(set) var autoPromptPending: Bool = false

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let authenticator: Authenticator
    @ObservationIgnored private let now: @Sendable () -> ContinuousClock.Instant
    /// When the app last entered the background. `ContinuousClock` keeps counting while the
    /// device sleeps and ignores wall-clock changes, so the grace period cannot be stretched by
    /// changing the system time.
    @ObservationIgnored private var backgroundedAt: ContinuousClock.Instant?

    public init(
        userDefaults: UserDefaults = .standard,
        authenticator: Authenticator? = nil,
        now: @escaping @Sendable () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.userDefaults = userDefaults
        self.authenticator = authenticator ?? Self.defaultDeviceAuthenticator
        self.now = now
        let stored = userDefaults.bool(forKey: Self.enabledDefaultsKey)
        self.isEnabled = stored
        self.isLocked = stored
        self.autoPromptPending = stored
        self.lockDelay = LockDelay(rawValue: userDefaults.integer(forKey: Self.delayDefaultsKey)) ?? .immediate
    }

    public func lockIfEnabled() {
        guard isEnabled else { return }
        isLocked = true
        autoPromptPending = true
        lastError = nil
    }

    public func setLockDelay(_ delay: LockDelay) {
        lockDelay = delay
        userDefaults.set(delay.rawValue, forKey: Self.delayDefaultsKey)
    }

    // MARK: Scene lifecycle

    /// The scene stopped being frontmost (`.inactive`). iOS only: on macOS `.inactive` just means
    /// another window has focus.
    public func sceneWillResignActive() {
        guard isEnabled else { return }
        isObscured = true
    }

    /// The scene entered the background. Locks right away when no grace period is set, so the
    /// app-switcher snapshot and the first frame after returning never show content.
    public func sceneDidEnterBackground() {
        guard isEnabled else { return }
        isObscured = true
        if backgroundedAt == nil { backgroundedAt = now() }
        if lockDelay == .immediate {
            lockIfEnabled()
        } else if isLocked {
            // Still locked from before: coming back may prompt once more.
            autoPromptPending = true
        }
    }

    /// The scene is frontmost again. Locks when the background trip outlasted the grace period;
    /// the lock overlay then asks for authentication (see `HCAppLockGateModifier`).
    public func sceneDidBecomeActive() {
        defer { isObscured = false }
        guard isEnabled else {
            backgroundedAt = nil
            return
        }
        guard let since = backgroundedAt else { return }
        backgroundedAt = nil
        if now() - since >= .seconds(lockDelay.rawValue) {
            lockIfEnabled()
        }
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

            switch await authenticator("验证身份以开启 HappyClaw 应用锁") {
            case .succeeded:
                isEnabled = true
                userDefaults.set(true, forKey: Self.enabledDefaultsKey)
                lastError = nil
                return true
            case let .unavailable(reason):
                lastError = reason
                return false
            case .failed:
                lastError = "验证未通过，未开启应用锁"
                return false
            }
        }

        guard isEnabled else { return true }
        isUnlocking = true
        lastError = nil
        defer { isUnlocking = false }

        switch await authenticator("验证身份以关闭 HappyClaw 应用锁") {
        case .succeeded:
            isEnabled = false
            isLocked = false
            lastError = nil
            userDefaults.set(false, forKey: Self.enabledDefaultsKey)
            return true
        case let .unavailable(reason):
            // Device no longer has passcode/biometrics configured: disarm to avoid permanent lockout.
            isEnabled = false
            isLocked = false
            lastError = "\(reason)，已自动关闭应用锁"
            userDefaults.set(false, forKey: Self.enabledDefaultsKey)
            return true
        case .failed:
            lastError = "验证未通过，应用锁保持开启"
            return false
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

        switch await authenticator("验证身份以解锁 HappyClaw") {
        case .succeeded:
            isLocked = false
            lastError = nil
        case let .unavailable(reason):
            // Never trap the user behind an un-dismissible lock screen when the OS has no credentials.
            isEnabled = false
            isLocked = false
            lastError = "\(reason)，已自动解除应用锁"
            userDefaults.set(false, forKey: Self.enabledDefaultsKey)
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
        return AppLockCoordinator(userDefaults: defaults) { _ in
            try? await Task.sleep(for: .milliseconds(300))
            return rejects ? .failed : .succeeded
        }
    }
    #endif

    private nonisolated static func defaultDeviceAuthenticator(reason: String) async -> AuthOutcome {
        let context = LAContext()
        context.localizedCancelTitle = "取消"
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            return Self.mapLocalAuthenticationError(policyError)
        }

        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return ok ? .succeeded : .failed
        } catch {
            return Self.mapLocalAuthenticationError(error as NSError)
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

/// Reusable lock overlay modifier applied to BOTH the main window (`HappyClawRootView`)
/// and secondary macOS scenes (`Settings` window `⌘,`) so no window bypasses App Lock.
/// Keeps `content` structurally stable across lock/unlock transitions (never swaps
/// `_ConditionalContent` branches), hides locked content from VoiceOver, and covers the window
/// with an opaque + material shield so there is neither root view-tree teardown nor idle blur cost.
public struct HCAppLockGateModifier: ViewModifier {
    @Environment(\.hcPalette) private var palette
    @Environment(\.scenePhase) private var scenePhase
    let coordinator: AppLockCoordinator

    public init(coordinator: AppLockCoordinator = .shared) {
        self.coordinator = coordinator
    }

    public func body(content: Content) -> some View {
        content
            .disabled(coordinator.isLocked)
            .accessibilityHidden(coordinator.isLocked || coordinator.isObscured)
            .overlay {
                if coordinator.isLocked {
                    ZStack {
                        palette.canvas
                            .ignoresSafeArea()
                        Rectangle()
                            .fill(.ultraThinMaterial)
                            .ignoresSafeArea()
                        VStack(spacing: 18) {
                            HCBrandMark(size: 58)
                            Text("HappyClaw 已锁定")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                            if let err = coordinator.lastError {
                                Text(err)
                                    .font(.caption)
                                    .foregroundStyle(palette.danger)
                            }
                            Button {
                                Task { await coordinator.unlock() }
                            } label: {
                                Label("使用 Face ID / Touch ID / 密码解锁", systemImage: "lock.open.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 18)
                                    .padding(.vertical, 10)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(palette.accent)
                            .disabled(coordinator.isUnlocking)
                        }
                        .padding(24)
                    }
                    // Navigation-bar items live outside this SwiftUI subtree, so hiding `content`
                    // does not reach them; marking the lock modal makes VoiceOver skip everything
                    // behind it, including the session title in the bar.
                    .accessibilityElement(children: .contain)
                    .accessibilityAddTraits(.isModal)
                    // Ask only while the scene is frontmost: the lock appears as the app enters the
                    // background, where LocalAuthentication fails at once (`notInteractive`) and would
                    // leave an error and a busy flag behind. Re-runs when the scene becomes active, but
                    // asks on its own only once per lock, so a cancelled Face ID sheet does not reopen.
                    // Multi-window macOS (main + Settings ⌘,) may mount two lock overlays concurrently;
                    // the first to run consumes `autoPromptPending`, so only one sheet appears.
                    .task(id: scenePhase) {
                        guard scenePhase == .active else { return }
                        await coordinator.autoUnlockIfPending()
                    }
                } else if coordinator.isObscured {
                    ZStack {
                        palette.canvas
                            .ignoresSafeArea()
                        HCBrandMark(size: 58)
                    }
                    .accessibilityHidden(true)
                }
            }
    }
}

public extension View {
    func hcAppLockGate(coordinator: AppLockCoordinator = .shared) -> some View {
        modifier(HCAppLockGateModifier(coordinator: coordinator))
    }
}
