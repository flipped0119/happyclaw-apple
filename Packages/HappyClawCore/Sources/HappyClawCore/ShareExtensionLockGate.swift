import Foundation
import HappyClawKit

/// Wraps an evaluated authentication context (such as `LAContext`) across concurrency boundaries
/// without importing `LocalAuthentication` into `HappyClawCore` or `HappyClawKit`.
///
/// `@unchecked Sendable` safety invariant: `LAContext` is NOT thread-safe for concurrent mutation.
/// Instances of `HCAuthContextBox` are created inside a local authentication callback after
/// `evaluatePolicy` completes, handed off once to a single `@MainActor` owner (`AppLockCoordinator`
/// or `ShareModel`), and thereafter accessed exclusively from that single isolation domain as an
/// immutable read-only handle passed to `SecItemCopyMatching`. Never mutate or share a single
/// `HCAuthContextBox` concurrently across multiple tasks.
public final class HCAuthContextBox: @unchecked Sendable {
    public let rawValue: AnyObject

    public init(_ rawValue: AnyObject) {
        self.rawValue = rawValue
    }
}

/// Captures the evaluated authentication context and lock policy snapshot from a single Share sheet
/// authorization so subsequent send-time and post-mutation checks can verify credentials
/// non-interactively without prompting biometric authentication a second time.
public struct HCShareAuthorizationResult: Sendable {
    public let outcome: HCShareGateOutcome
    public let authenticationContext: HCAuthContextBox?
    public let lockStateAtAuthorization: HCAppLockState?

    public init(
        outcome: HCShareGateOutcome,
        authenticationContext: HCAuthContextBox? = nil,
        lockStateAtAuthorization: HCAppLockState? = nil
    ) {
        self.outcome = outcome
        self.authenticationContext = authenticationContext
        self.lockStateAtAuthorization = lockStateAtAuthorization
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

    /// Pure decision function combining Keychain lock state, snapshot lock state, and protected
    /// credential presence (strictly fail-closed).
    /// When lock state is missing (`nil`) but protected credentials exist in the shared Keychain,
    /// always requires authentication rather than allowing unauthenticated access.
    public static func evaluateDecision(
        keychainLockState: HCAppLockState?,
        snapshotLockState: HCAppLockState?,
        hasProtectedCredentials: Bool = false,
        at now: Date
    ) -> HCShareLockDecision {
        if let effective = HCAppLockState.strictest(keychainLockState, snapshotLockState) {
            if effective.requiresAuthentication(at: now) {
                return .requireAuthentication
            }
            return hasProtectedCredentials ? .requireAuthentication : .allowWithoutAuth
        }
        return hasProtectedCredentials ? .requireAuthentication : .allowWithoutAuth
    }

    /// Authorizes Share Extension access before creating any API client or issuing any network call.
    public func authorize() async -> HCShareGateOutcome {
        await authorizeWithContext().outcome
    }

    /// Authorizes Share Extension access and returns the evaluated `LAContext` (if any) plus the
    /// lock state observed at authorization time so `verifyBeforeSend` can reuse the context
    /// non-interactively within the same Share sheet lifecycle.
    public func authorizeWithContext() async -> HCShareAuthorizationResult {
        let keychainState = lockStateStore?.load()
        let snapshotState = snapshotLockStateProvider()
        let effectiveState = HCAppLockState.strictest(keychainState, snapshotState)
        let hasProtected = credentialStore?.hasProtectedCredentials ?? false
        let decision = Self.evaluateDecision(
            keychainLockState: keychainState,
            snapshotLockState: snapshotState,
            hasProtectedCredentials: hasProtected,
            at: now()
        )

        switch decision {
        case .requireAuthentication:
            return await authenticateAndLoadProtected(effectiveState: effectiveState)

        case .allowWithoutAuth:
            guard let credentialStore else {
                if effectiveState?.enabled == true {
                    return HCShareAuthorizationResult(
                        outcome: .locked(message: Self.unlockRequiredMessage),
                        lockStateAtAuthorization: effectiveState
                    )
                }
                return HCShareAuthorizationResult(
                    outcome: .notSignedIn(message: Self.signInRequiredMessage),
                    lockStateAtAuthorization: effectiveState
                )
            }
            if let unprotected = credentialStore.loadUnprotected() {
                return HCShareAuthorizationResult(
                    outcome: .authorized(unprotected),
                    authenticationContext: nil,
                    lockStateAtAuthorization: effectiveState
                )
            }
            if effectiveState?.enabled == true {
                return HCShareAuthorizationResult(
                    outcome: .locked(message: Self.unlockRequiredMessage),
                    lockStateAtAuthorization: effectiveState
                )
            }
            return HCShareAuthorizationResult(
                outcome: .notSignedIn(message: Self.signInRequiredMessage),
                lockStateAtAuthorization: effectiveState
            )
        }
    }

    /// Re-verifies lock policy and credential identity right before sending without triggering a
    /// second biometric prompt: reuses `authenticationContext` from `authorizeWithContext()` for a
    /// non-interactive Keychain check and still rejects if the main app locked, signed out, or
    /// switched accounts while the share sheet stayed open.
    public func verifyBeforeSend(
        expectedCredentials: ServerCredentials,
        authenticationContext: HCAuthContextBox? = nil,
        lockStateAtAuthorization: HCAppLockState? = nil
    ) async -> HCShareGateOutcome {
        verifyCredentialsNonInteractively(
            expectedCredentials: expectedCredentials,
            authenticationContext: authenticationContext,
            lockStateAtAuthorization: lockStateAtAuthorization
        )
    }

    /// Synchronous non-interactive verification of App Lock state and credential identity, suitable
    /// for pre-send checks as well as post-`createSession` / post-`sendMessage` consistency checks.
    public func verifyCredentialsNonInteractively(
        expectedCredentials: ServerCredentials,
        authenticationContext: HCAuthContextBox? = nil,
        lockStateAtAuthorization: HCAppLockState? = nil
    ) -> HCShareGateOutcome {
        let keychainState = lockStateStore?.load()
        let snapshotState = snapshotLockStateProvider()
        let effectiveState = HCAppLockState.strictest(keychainState, snapshotState)
        let hasProtected = credentialStore?.hasProtectedCredentials ?? false
        let decision = Self.evaluateDecision(
            keychainLockState: keychainState,
            snapshotLockState: snapshotState,
            hasProtectedCredentials: hasProtected,
            at: now()
        )

        if let effectiveState, effectiveState.enabled {
            if let initial = lockStateAtAuthorization {
                if !initial.enabled {
                    return .locked(message: Self.unlockRequiredMessage)
                }
                if initial.lastActiveAt != nil, effectiveState.lastActiveAt == nil {
                    return .locked(message: Self.unlockRequiredMessage)
                }
            }
        }

        guard let credentialStore else {
            if effectiveState?.enabled == true {
                return .locked(message: Self.unlockRequiredMessage)
            }
            return .notSignedIn(message: "登录状态已改变，请取消分享并重新打开。")
        }

        switch decision {
        case .requireAuthentication:
            guard let authenticationContext else {
                return .locked(message: Self.unlockRequiredMessage)
            }
            if let protected = credentialStore.loadProtected(authenticationContext: authenticationContext.rawValue) {
                guard protected == expectedCredentials else {
                    return .notSignedIn(message: "登录状态已改变，请取消分享并重新打开。")
                }
                return .authorized(protected)
            }
            if credentialStore.hasProtectedCredentials {
                return .locked(message: Self.unlockRequiredMessage)
            }
            if let unprotected = credentialStore.loadUnprotected() {
                guard unprotected == expectedCredentials else {
                    return .notSignedIn(message: "登录状态已改变，请取消分享并重新打开。")
                }
                return .authorized(unprotected)
            }
            return .notSignedIn(message: "登录状态已改变，请取消分享并重新打开。")

        case .allowWithoutAuth:
            if let unprotected = credentialStore.loadUnprotected() {
                guard unprotected == expectedCredentials else {
                    return .notSignedIn(message: "登录状态已改变，请取消分享并重新打开。")
                }
                return .authorized(unprotected)
            }
            if effectiveState?.enabled == true {
                return .locked(message: Self.unlockRequiredMessage)
            }
            return .notSignedIn(message: "登录状态已改变，请取消分享并重新打开。")
        }
    }

    private func authenticateAndLoadProtected(effectiveState: HCAppLockState?) async -> HCShareAuthorizationResult {
        switch await authenticator(Self.authReason) {
        case let .succeeded(contextBox):
            guard let credentialStore else {
                return HCShareAuthorizationResult(
                    outcome: .locked(message: Self.unlockRequiredMessage),
                    lockStateAtAuthorization: effectiveState
                )
            }
            if let protected = credentialStore.loadProtected(authenticationContext: contextBox?.rawValue) {
                return HCShareAuthorizationResult(
                    outcome: .authorized(protected),
                    authenticationContext: contextBox,
                    lockStateAtAuthorization: effectiveState
                )
            }
            if let fallback = credentialStore.loadUnprotected() {
                return HCShareAuthorizationResult(
                    outcome: .authorized(fallback),
                    authenticationContext: contextBox,
                    lockStateAtAuthorization: effectiveState
                )
            }
            return HCShareAuthorizationResult(
                outcome: .locked(message: Self.unlockRequiredMessage),
                lockStateAtAuthorization: effectiveState
            )
        case .failed, .cancelled, .unavailable:
            return HCShareAuthorizationResult(
                outcome: .locked(message: Self.unlockRequiredMessage),
                lockStateAtAuthorization: effectiveState
            )
        }
    }
}
