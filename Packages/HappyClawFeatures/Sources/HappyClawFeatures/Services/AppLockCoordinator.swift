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

    public nonisolated static let didUnlockNotification = Notification.Name("happyclaw.apple.appLockDidUnlock")

    private static let enabledDefaultsKey = "happyclaw.apple.app_lock_enabled.v1"
    private static let delayDefaultsKey = "happyclaw.apple.app_lock_delay.v1"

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
    @ObservationIgnored private let authenticator: Authenticator
    @ObservationIgnored private let now: @Sendable () -> ContinuousClock.Instant
    /// The latest phase of every window showing the lock gate, keyed by a per-window id.
    @ObservationIgnored private var scenePhases: [UUID: ScenePhase] = [:]
    /// The unstructured task running the overlay's automatic authentication. Held here rather than
    /// in a view `.task`, which SwiftUI cancels when the Face ID sheet makes the scene inactive.
    @ObservationIgnored private var autoUnlockTask: Task<Void, Never>?
    /// When the last foreground window left the foreground. `ContinuousClock` keeps counting while the
    /// device sleeps and ignores wall-clock changes, so the grace period cannot be stretched by
    /// changing the system time.
    @ObservationIgnored private var backgroundedAt: ContinuousClock.Instant?
    @ObservationIgnored private var unlockObservers: [UUID: @MainActor () -> Void] = [:]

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

    @discardableResult
    public func addUnlockObserver(_ handler: @escaping @MainActor () -> Void) -> UUID {
        let id = UUID()
        unlockObservers[id] = handler
        return id
    }

    public func removeUnlockObserver(_ id: UUID) {
        unlockObservers.removeValue(forKey: id)
    }

    private func notifyDidUnlock() {
        NotificationCenter.default.post(name: Self.didUnlockNotification, object: self)
        let handlers = Array(unlockObservers.values)
        for handler in handlers {
            handler()
        }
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
            switch await authenticator("验证身份以延长 HappyClaw 应用锁的等待时间") {
            case .succeeded:
                break
            case let .unavailable(reason):
                lastError = reason
                return false
            case .failed:
                lastError = "验证未通过，保持原来的等待时间"
                return false
            }
        }
        lockDelay = delay
        userDefaults.set(delay.rawValue, forKey: Self.delayDefaultsKey)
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
            }
        }
        if Self.coversWindow(in: phase) {
            obscuredScenes.insert(scene)
        } else {
            obscuredScenes.remove(scene)
        }
    }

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

private struct HCAppLockOverlayContent: View {
    let coordinator: AppLockCoordinator
    let palette: HappyClawPalette

    var body: some View {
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
        .environment(\.hcPalette, palette)
        // Navigation-bar items live outside this SwiftUI subtree, so hiding `content`
        // does not reach them; marking the lock modal makes VoiceOver skip everything
        // behind it, including the session title in the bar.
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }
}

private struct HCPrivacyCoverContent: View {
    let palette: HappyClawPalette

    var body: some View {
        ZStack {
            palette.canvas
                .ignoresSafeArea()
            HCBrandMark(size: 58)
        }
        .environment(\.hcPalette, palette)
        .accessibilityHidden(true)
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
    /// Identifies this window to the coordinator, which keeps scene state per window.
    @State private var sceneID = UUID()
    let coordinator: AppLockCoordinator

    public init(coordinator: AppLockCoordinator = .shared) {
        self.coordinator = coordinator
    }

    /// This window's privacy cover. On iOS the window's own phase is read directly as well, so the
    /// cover is already up in the frame where the window stops being frontmost, before the
    /// coordinator hears about it.
    private var isCovered: Bool {
        guard coordinator.isEnabled else { return false }
        #if os(iOS)
        if scenePhase != .active { return true }
        #endif
        return coordinator.isSceneObscured(sceneID)
    }

    public func body(content: Content) -> some View {
        content
            .disabled(coordinator.isLocked)
            .accessibilityHidden(coordinator.isLocked || isCovered)
            .overlay {
                if coordinator.isLocked {
                    #if os(iOS)
                    // On iOS, sheets and full-screen covers are presented by UIKit above this
                    // root view, so the interactive lock screen lives in the top-level
                    // `HCPrivacyShieldController` UIWindow (`windowLevel = .alert + 1`). Keep an
                    // opaque backdrop here for the first frame before the shield window attaches,
                    // and run the `scenePhase` auto-unlock task here.
                    HCPrivacyCoverContent(palette: palette)
                        .task(id: scenePhase) {
                            guard scenePhase == .active else { return }
                            coordinator.requestAutoUnlock()
                        }
                    #else
                    HCAppLockOverlayContent(coordinator: coordinator, palette: palette)
                        // Ask only while the scene is frontmost: the lock appears as the app enters
                        // the background, where LocalAuthentication fails at once (`notInteractive`)
                        // and would leave an error and a busy flag behind. Re-runs when the scene
                        // becomes active, but asks on its own only once per lock, so a cancelled
                        // authentication sheet does not reopen.
                        // Multi-window macOS (main + Settings ⌘,) may mount two lock overlays
                        // concurrently; the first to run consumes `autoPromptPending`, so only one
                        // sheet appears.
                        .task(id: scenePhase) {
                            guard scenePhase == .active else { return }
                            coordinator.requestAutoUnlock()
                        }
                    #endif
                } else if isCovered {
                    HCPrivacyCoverContent(palette: palette)
                }
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                coordinator.sceneDidChangePhase(sceneID, to: phase)
            }
            #if os(iOS)
            // Sheets and full-screen covers are presented by UIKit above this view, so a SwiftUI
            // overlay on the root view sits underneath them; a top-level window above the whole
            // scene covers and blocks interaction with all sheets while locked or obscured.
            .background {
                HCPrivacyShieldAnchor(
                    coordinator: coordinator,
                    isLocked: coordinator.isLocked,
                    isCovered: isCovered,
                    isActive: scenePhase == .active,
                    palette: palette
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            #endif
            .onDisappear {
                // A rebuilt root view disappears before its replacement reports its phase; judging
                // "no window left" right here would lock the app for a window that is still open.
                let scene = sceneID
                Task { @MainActor in coordinator.sceneDidDisconnect(scene) }
            }
    }
}

public extension View {
    func hcAppLockGate(coordinator: AppLockCoordinator = .shared) -> some View {
        modifier(HCAppLockGateModifier(coordinator: coordinator))
    }
}

#if os(iOS)
import UIKit

private struct HCPrivacyShieldRootView: View {
    let coordinator: AppLockCoordinator
    let showInteractiveLock: Bool
    let palette: HappyClawPalette

    var body: some View {
        if showInteractiveLock && coordinator.isLocked {
            HCAppLockOverlayContent(coordinator: coordinator, palette: palette)
        } else {
            HCPrivacyCoverContent(palette: palette)
        }
    }
}

/// Shows the privacy cover and interactive lock screen in a top-level window above everything the
/// app presents in this window scene — sheets, full-screen covers, and alerts included, which a
/// SwiftUI overlay on the root view sits underneath.
@MainActor
final class HCPrivacyShieldController {
    private var window: UIWindow?
    private var host: UIHostingController<HCPrivacyShieldRootView>?
    private weak var scene: UIWindowScene?
    private weak var hostWindow: UIWindow?

    func apply(
        coordinator: AppLockCoordinator,
        isLocked: Bool,
        isCovered: Bool,
        isActive: Bool,
        hostWindow: UIWindow?,
        palette: HappyClawPalette
    ) {
        let scene = hostWindow?.windowScene
        if scene !== self.scene {
            tearDown()
            self.scene = scene
        }
        self.hostWindow = hostWindow
        guard let scene else { return }

        let shouldShow = isLocked || isCovered
        let showInteractiveLock = isLocked && isActive
        let rootView = HCPrivacyShieldRootView(
            coordinator: coordinator,
            showInteractiveLock: showInteractiveLock,
            palette: palette
        )

        if let host {
            host.rootView = rootView
        } else if shouldShow {
            let host = UIHostingController(rootView: rootView)
            let window = UIWindow(windowScene: scene)
            // Above sheets, full-screen covers, and alerts; system UI (Face ID, permission
            // prompts) stays on top.
            window.windowLevel = .alert + 1
            window.rootViewController = host
            window.accessibilityIdentifier = "app-privacy-shield"
            self.host = host
            self.window = window
        }

        guard let window else { return }
        window.overrideUserInterfaceStyle = hostWindow?.overrideUserInterfaceStyle ?? .unspecified
        window.isUserInteractionEnabled = isLocked
        window.accessibilityViewIsModal = showInteractiveLock

        if shouldShow {
            if showInteractiveLock {
                hostWindow?.endEditing(true)
                if window.isHidden || !window.isKeyWindow {
                    window.makeKeyAndVisible()
                }
            } else {
                window.isHidden = false
                if !isLocked && window.isKeyWindow {
                    restoreKeyWindow(in: scene, excluding: window)
                }
            }
        } else {
            let wasKey = window.isKeyWindow
            window.isHidden = true
            if wasKey {
                restoreKeyWindow(in: scene, excluding: window)
            }
        }
    }

    func tearDown() {
        let wasKey = window?.isKeyWindow == true
        let oldScene = scene
        let oldWindow = window
        window?.isUserInteractionEnabled = false
        window?.accessibilityViewIsModal = false
        window?.isHidden = true
        window = nil
        host = nil
        if wasKey, let oldScene {
            restoreKeyWindow(in: oldScene, excluding: oldWindow)
        }
    }

    private func restoreKeyWindow(in scene: UIWindowScene, excluding shield: UIWindow?) {
        if let hostWindow, hostWindow !== shield, !hostWindow.isHidden {
            hostWindow.makeKey()
        } else if let fallback = scene.windows.first(where: { $0 !== shield && !$0.isHidden }) {
            fallback.makeKey()
        }
    }
}

/// A zero-size view inside the gated window that finds its window scene and drives the shield.
struct HCPrivacyShieldAnchor: UIViewRepresentable {
    let coordinator: AppLockCoordinator
    let isLocked: Bool
    let isCovered: Bool
    let isActive: Bool
    let palette: HappyClawPalette

    final class AnchorView: UIView {
        var onWindowChange: (() -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?()
        }
    }

    func makeCoordinator() -> HCPrivacyShieldController { HCPrivacyShieldController() }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: AnchorView, context: Context) {
        let controller = context.coordinator
        let coordinator = coordinator
        let isLocked = isLocked
        let isCovered = isCovered
        let isActive = isActive
        let palette = palette
        // The first update can run before the view is in a window; apply again once it is.
        view.onWindowChange = { [weak view] in
            controller.apply(
                coordinator: coordinator,
                isLocked: isLocked,
                isCovered: isCovered,
                isActive: isActive,
                hostWindow: view?.window,
                palette: palette
            )
        }
        controller.apply(
            coordinator: coordinator,
            isLocked: isLocked,
            isCovered: isCovered,
            isActive: isActive,
            hostWindow: view.window,
            palette: palette
        )
    }

    static func dismantleUIView(_ view: AnchorView, coordinator: HCPrivacyShieldController) {
        view.onWindowChange = nil
        coordinator.tearDown()
    }
}
#endif
