import Foundation
import HappyClawCore
import HappyClawSession

/// Five-state device-binding and privacy-policy activation lifecycle (RFC-0002 §3.3).
public enum HCDevicePolicyActivationState: String, Equatable, Sendable, Codable {
    case created
    case authenticated
    case bound
    case policyApplied
    case registered
    case legacyConfirmed
    case revoked
}

/// Read-only diagnostic summary exposed by `AccountSessionLiveActivityHook` for Settings and support views.
public struct HCLiveActivityDiagnosticSnapshot: Equatable, Sendable {
    public let isSupportedOnPlatform: Bool
    public let areActivitiesEnabled: Bool
    public let isFeatureEnabled: Bool
    public let activeActivityCount: Int
    public let primaryActivityID: String?
    public let fleetInstanceID: String?
    public let hasPushToStartToken: Bool
    public let hasActivityPushToken: Bool
    public let lastReconcileAt: Date?
    public let lastStatusMessage: String?
    public let activationState: HCDevicePolicyActivationState

    public init(
        isSupportedOnPlatform: Bool = false,
        areActivitiesEnabled: Bool = false,
        isFeatureEnabled: Bool = false,
        activeActivityCount: Int = 0,
        primaryActivityID: String? = nil,
        fleetInstanceID: String? = nil,
        hasPushToStartToken: Bool = false,
        hasActivityPushToken: Bool = false,
        lastReconcileAt: Date? = nil,
        lastStatusMessage: String? = nil,
        activationState: HCDevicePolicyActivationState = .created
    ) {
        self.isSupportedOnPlatform = isSupportedOnPlatform
        self.areActivitiesEnabled = areActivitiesEnabled
        self.isFeatureEnabled = isFeatureEnabled
        self.activeActivityCount = activeActivityCount
        self.primaryActivityID = primaryActivityID
        self.fleetInstanceID = fleetInstanceID
        self.hasPushToStartToken = hasPushToStartToken
        self.hasActivityPushToken = hasActivityPushToken
        self.lastReconcileAt = lastReconcileAt
        self.lastStatusMessage = lastStatusMessage
        self.activationState = activationState
    }

    public static let unavailable = HCLiveActivityDiagnosticSnapshot()
}

/// Reason an `AccountSession` entered an authenticated live state (RFC-0002 §3.3).
public enum AccountSessionAuthReadinessReason: String, Equatable, Sendable {
    /// Cold-start credential restoration transitioned `.restoring → .live` (reuse existing binding).
    case restoredLive
    /// Interactive sign-in committed a freshly authenticated session (controlled rebind).
    case interactiveSignIn
    /// Active session re-verified or rotated credentials.
    case sessionReauthenticated
}

/// Immutable event emitted when an `AccountSession` becomes authenticated and ready for device-policy activation.
public struct AccountSessionAuthReadinessEvent: Equatable, Sendable {
    public let sessionID: AccountSessionID
    public let serverURL: String
    public let userID: String?
    public let username: String?
    public let reason: AccountSessionAuthReadinessReason
    public let isEphemeral: Bool

    public init(
        sessionID: AccountSessionID,
        serverURL: String,
        userID: String? = nil,
        username: String? = nil,
        reason: AccountSessionAuthReadinessReason,
        isEphemeral: Bool
    ) {
        self.sessionID = sessionID
        self.serverURL = serverURL
        self.userID = userID
        self.username = username
        self.reason = reason
        self.isEphemeral = isEphemeral
    }
}

/// Main-actor callback contract invoked when an `AccountSession` reaches authenticated readiness.
public typealias AccountSessionAuthReadinessHandler = @MainActor (AccountSessionAuthReadinessEvent) -> Void

/// Mount point on `AccountSession` for the iOS Fleet `LiveActivityCoordinator` (RFC-0002 §3.3 / §7.0).
/// Keeps `HappyClawFeatures` decoupled from `ActivityKit` and the host app target.
@MainActor
public protocol AccountSessionLiveActivityHook: AnyObject {
    /// Latest diagnostic snapshot for Settings and troubleshooting views.
    var diagnosticSnapshot: HCLiveActivityDiagnosticSnapshot { get }

    /// Starts ActivityKit observation and reconciles local Live Activities with the server.
    func startAndReconcile() async

    /// Applies an incremental fleet state refresh signal (e.g., WS event or local projection update).
    func handleFleetSignal(reason: String) async

    /// Responds to Live Activity preference or privacy policy changes.
    func handlePolicyOrPreferenceChange() async

    /// Synchronous teardown phase called at the start of `AccountSession.close(reason:)`.
    func prepareForClose(reason: AccountCloseReason)

    /// Asynchronous teardown phase awaited after `AccountTaskScope` drains.
    func stop(reason: AccountCloseReason) async
}

public extension AccountSessionLiveActivityHook {
    func handleFleetSignal(reason: String) async {}
    func handlePolicyOrPreferenceChange() async {}
    func prepareForClose(reason: AccountCloseReason) {}
}

/// Mount point on `AccountSession` for `APNsDevicePolicyCoordinator` (RFC-0002 §3.3 / §4.3 / §7.0).
@MainActor
public protocol AccountSessionDevicePolicyHook: AnyObject {
    /// Current device-binding and policy lifecycle stage.
    var activationState: HCDevicePolicyActivationState { get }

    /// Runs the five-state activation flow (`created → authenticated → bound → policyApplied → registered`).
    func activateIfAuthenticated(reason: AccountSessionAuthReadinessReason) async

    /// Synchronizes privacy policy changes (e.g., explicit App Lock toggle) without violating the REST matrix.
    func syncPrivacyPolicyIfNeeded(reason: String) async

    /// Sends a foreground device presence heartbeat when eligible.
    func sendForegroundPresenceIfEligible() async

    /// Synchronous teardown phase called at the start of `AccountSession.close(reason:)`.
    func prepareForClose(reason: AccountCloseReason)

    /// Asynchronous teardown phase awaited after `AccountTaskScope` drains.
    func stop(reason: AccountCloseReason) async
}

public extension AccountSessionDevicePolicyHook {
    func syncPrivacyPolicyIfNeeded(reason: String) async {}
    func sendForegroundPresenceIfEligible() async {}
    func prepareForClose(reason: AccountCloseReason) {}
}
