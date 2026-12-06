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

    private nonisolated static func defaultDeviceAuthenticator(reason: String) async -> AuthOutcome {
        let context = LAContext()
        context.localizedCancelTitle = "取消"
        var policyError: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &policyError) else {
            let reasonText = Self.unavailableDescription(for: policyError)
            return .unavailable(reasonText)
        }

        do {
            let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return ok ? .succeeded : .failed
        } catch let error as LAError {
            switch error.code {
            case .passcodeNotSet, .biometryNotAvailable, .biometryNotEnrolled:
                return .unavailable(Self.unavailableDescription(for: error as NSError))
            default:
                return .failed
            }
        } catch {
            return .failed
        }
    }

    private nonisolated static func unavailableDescription(for error: NSError?) -> String {
        guard let code = error.map({ LAError.Code(rawValue: $0.code) }) else {
            return "当前设备未配置密码或生物识别"
        }
        switch code {
        case .passcodeNotSet:
            return "当前设备未设置解锁密码，无法启用应用锁"
        case .biometryNotAvailable, .biometryNotEnrolled:
            return "当前设备未启用生物识别或系统密码"
        default:
            return "当前设备不支持身份验证"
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
