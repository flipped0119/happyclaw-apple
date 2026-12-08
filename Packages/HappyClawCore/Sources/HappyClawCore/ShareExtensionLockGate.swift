import Foundation
import HappyClawKit

/// Wraps an evaluated authentication context (such as `LAContext`) across concurrency boundaries
/// without importing `LocalAuthentication` into `HappyClawCore` or `HappyClawKit`.
public final class HCAuthContextBox: @unchecked Sendable {
    public let rawValue: AnyObject

    public init(_ rawValue: AnyObject) {
        self.rawValue = rawValue
    }
}

/// Outcome of a local biometric / device passcode challenge in the Share Extension.
public enum HCShareAuthOutcome: Sendable {
    case succeeded(HCAuthContextBox?)
    case failed
    case cancelled
    case unavailable
}

/// Pure lock-gate decision derived from shared App Lock state before any network call.
public enum HCShareLockDecision: Equatable, Sendable {
    case allowWithoutAuth
    case requireAuthentication
}

/// Final authorization result of the Share Extension gate.
public enum HCShareGateOutcome: Equatable, Sendable {
    case authorized(ServerCredentials)
    case locked(message: String)
    case notSignedIn(message: String)
}

/// Enforces RFC-0001 #115 (5.1) for the Share Extension:
/// - Evaluates App Lock state (`enabled`, `delaySeconds`, `lastActiveAt`) BEFORE any network request.
/// - When App Lock is enabled and the grace period has elapsed (or only userPresence-protected
///   credentials exist after plaintext token clearing), requires live local authentication first.
/// - On failure or cancellation, rejects immediately with `"请先解锁 HappyClaw"` without sending,
///   queuing, or persisting shared content.
public struct HCShareExtensionLockGate: Sendable {
    public typealias Authenticator = @Sendable (String) async -> HCShareAuthOutcome

    public static let unlockRequiredMessage = "请先解锁 HappyClaw"
    public static let signInRequiredMessage = "请先打开 HappyClaw 登录，以同步分享凭据。Demo 模式不支持发送。"
    public static let authReason = "验证身份以使用 HappyClaw 分享"

    private let lockStateStore: (any AppLockStateStoring)?
    private let credentialStore: (any CredentialStoring)?
    private let snapshotLockStateProvider: @Sendable () -> HCAppLockState?
    private let authenticator: Authenticator
    private let now: @Sendable () -> Date

    public init(
        lockStateStore: (any AppLockStateStoring)?,
        credentialStore: (any CredentialStoring)?,
        snapshotLockStateProvider: @escaping @Sendable () -> HCAppLockState? = { nil },
        authenticator: @escaping Authenticator,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.lockStateStore = lockStateStore
        self.credentialStore = credentialStore
        self.snapshotLockStateProvider = snapshotLockStateProvider
        self.authenticator = authenticator
        self.now = now
    }

    /// Pure decision function combining Keychain lock state and snapshot lock state (fail-closed).
    public static func evaluateDecision(
        keychainLockState: HCAppLockState?,
        snapshotLockState: HCAppLockState?,
        at now: Date
    ) -> HCShareLockDecision {
        guard let effective = HCAppLockState.strictest(keychainLockState, snapshotLockState) else {
            return .allowWithoutAuth
        }
        return effective.requiresAuthentication(at: now) ? .requireAuthentication : .allowWithoutAuth
    }

    /// Authorizes Share Extension access before creating any API client or issuing any network call.
    public func authorize() async -> HCShareGateOutcome {
        let keychainState = lockStateStore?.load()
        let snapshotState = snapshotLockStateProvider()
        let effectiveState = HCAppLockState.strictest(keychainState, snapshotState)
        let decision = Self.evaluateDecision(
            keychainLockState: keychainState,
            snapshotLockState: snapshotState,
            at: now()
        )

        switch decision {
        case .requireAuthentication:
            return await authenticateAndLoadProtected()

        case .allowWithoutAuth:
            guard let credentialStore else {
                if effectiveState?.enabled == true {
                    return .locked(message: Self.unlockRequiredMessage)
                }
                return .notSignedIn(message: Self.signInRequiredMessage)
            }
            if let unprotected = credentialStore.loadUnprotected() {
                return .authorized(unprotected)
            }
            // App Lock clears plaintext extension tokens; if protected credentials exist, authenticate
            // on demand to unlock them even when called during a grace window.
            if credentialStore.hasProtectedCredentials {
                return await authenticateAndLoadProtected()
            }
            if effectiveState?.enabled == true {
                return .locked(message: Self.unlockRequiredMessage)
            }
            return .notSignedIn(message: Self.signInRequiredMessage)
        }
    }

    /// Re-verifies lock policy and credential identity right before sending so an extension sheet
    /// left open past the grace period or after logout/lock in the main app cannot bypass App Lock.
    public func verifyBeforeSend(expectedCredentials: ServerCredentials) async -> HCShareGateOutcome {
        let outcome = await authorize()
        switch outcome {
        case let .authorized(current):
            guard current == expectedCredentials else {
                return .notSignedIn(message: "登录状态已改变，请取消分享并重新打开。")
            }
            return .authorized(current)
        case .locked, .notSignedIn:
            return outcome
        }
    }

    private func authenticateAndLoadProtected() async -> HCShareGateOutcome {
        switch await authenticator(Self.authReason) {
        case let .succeeded(contextBox):
            guard let credentialStore else {
                return .locked(message: Self.unlockRequiredMessage)
            }
            if let protected = credentialStore.loadProtected(authenticationContext: contextBox?.rawValue) {
                return .authorized(protected)
            }
            if let fallback = credentialStore.loadUnprotected() {
                return .authorized(fallback)
            }
            return .locked(message: Self.unlockRequiredMessage)
        case .failed, .cancelled, .unavailable:
            return .locked(message: Self.unlockRequiredMessage)
        }
    }
}
