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
    public typealias Authenticator = @Sendable (String) async -> Bool

    public static let shared = AppLockCoordinator()

    private static let enabledDefaultsKey = "happyclaw.apple.app_lock_enabled.v1"

    public private(set) var isEnabled: Bool
    public var isLocked: Bool = false
    public var isUnlocking: Bool = false
    public var lastError: String?

    @ObservationIgnored private let userDefaults: UserDefaults
    @ObservationIgnored private let authenticator: Authenticator

    public init(
        userDefaults: UserDefaults = .standard,
        authenticator: Authenticator? = nil
    ) {
        self.userDefaults = userDefaults
        self.authenticator = authenticator ?? Self.defaultDeviceAuthenticator
        let stored = userDefaults.bool(forKey: Self.enabledDefaultsKey)
        self.isEnabled = stored
        self.isLocked = stored
    }

    public func lockIfEnabled() {
        guard isEnabled else { return }
        isLocked = true
        lastError = nil
    }

    /// Enables App Lock immediately, or requires biometric/passcode authentication before disabling it.
    /// Never allows silently clearing `isLocked` when authentication fails or is cancelled.
    @discardableResult
    public func setEnabled(_ nextEnabled: Bool) async -> Bool {
        if nextEnabled {
            isEnabled = true
            userDefaults.set(true, forKey: Self.enabledDefaultsKey)
            lastError = nil
            return true
        }

        guard isEnabled else { return true }
        guard !isUnlocking else { return false }
        isUnlocking = true
        lastError = nil
        defer { isUnlocking = false }

        let verified = await authenticator("验证身份以关闭 HappyClaw 应用锁")
        guard verified else {
            lastError = "验证未通过，应用锁保持开启"
            return false
        }
        isEnabled = false
        isLocked = false
        lastError = nil
        userDefaults.set(false, forKey: Self.enabledDefaultsKey)
        return true
    }

    public func unlock() async {
        guard isLocked, !isUnlocking else { return }
        isUnlocking = true
        lastError = nil
        defer { isUnlocking = false }

        let verified = await authenticator("验证身份以解锁 HappyClaw")
        if verified {
            isLocked = false
            lastError = nil
        } else {
            lastError = "验证未通过，请重试"
        }
    }

    private nonisolated static func defaultDeviceAuthenticator(reason: String) async -> Bool {
        let context = LAContext()
        context.localizedCancelTitle = "取消"
        var policyError: NSError?
        let policy: LAPolicy = context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError)
            ? .deviceOwnerAuthentication
            : .deviceOwnerAuthenticationWithBiometrics

        do {
            return try await context.evaluatePolicy(policy, localizedReason: reason)
        } catch {
            return false
        }
    }
}

/// Reusable lock overlay modifier applied to BOTH the main window (`HappyClawRootView`)
/// and secondary macOS scenes (`Settings` window `⌘,`) so no window bypasses App Lock.
public struct HCAppLockGateModifier: ViewModifier {
    @Environment(\.hcPalette) private var palette
    let coordinator: AppLockCoordinator

    public init(coordinator: AppLockCoordinator = .shared) {
        self.coordinator = coordinator
    }

    public func body(content: Content) -> some View {
        ZStack {
            if coordinator.isLocked {
                content
                    .disabled(true)
                    .blur(radius: 14)
            } else {
                // Avoid attaching an idle .blur(radius: 0) CAFilter layer to the root hierarchy during normal 120fps scrolling.
                content
            }

            if coordinator.isLocked {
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
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.ultraThinMaterial)
                .ignoresSafeArea()
                .zIndex(200)
                // Multi-window macOS (main + Settings ⌘,) may mount two lock overlays concurrently;
                // `coordinator.unlock()` deduplicates via its `guard isLocked, !isUnlocking` gate.
                .task {
                    await coordinator.unlock()
                }
            }
        }
    }
}

public extension View {
    func hcAppLockGate(coordinator: AppLockCoordinator = .shared) -> some View {
        modifier(HCAppLockGateModifier(coordinator: coordinator))
    }
}
