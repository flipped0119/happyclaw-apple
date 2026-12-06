import Foundation
import LocalAuthentication
import Observation

/// Optional biometric App Lock (Face ID / Touch ID / Passcode) modeled after
/// Hermex `AppLock.swift` (MIT). Disabled by default; when enabled in Settings,
/// locks the app surface upon returning from background until authenticated.
@MainActor
@Observable
public final class AppLockCoordinator {
    public static let shared = AppLockCoordinator()

    private static let enabledDefaultsKey = "happyclaw.apple.app_lock_enabled.v1"

    public var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: Self.enabledDefaultsKey)
            if !isEnabled {
                isLocked = false
                lastError = nil
            }
        }
    }

    public var isLocked: Bool = false
    public var isUnlocking: Bool = false
    public var lastError: String?

    private init() {
        self.isEnabled = UserDefaults.standard.bool(forKey: Self.enabledDefaultsKey)
        self.isLocked = self.isEnabled
    }

    public func lockIfEnabled() {
        guard isEnabled else { return }
        isLocked = true
        lastError = nil
    }

    public func unlock() async {
        guard isLocked, !isUnlocking else { return }
        isUnlocking = true
        lastError = nil
        defer { isUnlocking = false }

        let context = LAContext()
        context.localizedCancelTitle = "取消"
        var policyError: NSError?
        let policy: LAPolicy = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError)
            ? .deviceOwnerAuthentication
            : .deviceOwnerAuthenticationWithBiometrics

        do {
            let ok = try await context.evaluatePolicy(
                policy,
                localizedReason: "验证身份以解锁 HappyClaw"
            )
            if ok {
                isLocked = false
                lastError = nil
            }
        } catch {
            lastError = "验证未通过，请重试"
        }
    }
}
