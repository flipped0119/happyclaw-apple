import Foundation
import HappyClawCore

/// Action resolved by `HCNotificationAutoPromptPolicy` when an authenticated account becomes ready.
public enum HCNotificationAutoPromptAction: Equatable, Sendable {
    /// Request system notification authorization (`.alert`, `.badge`, `.sound`) and register for APNs.
    case requestPermissionAndRegister
    /// Already authorized or provisionally authorized: silently call `registerForRemoteNotifications()`
    /// and synchronize the APNs device token to the current account without presenting any alert.
    case registerAndSyncSilently
    /// Do nothing (unauthenticated, demo/ephemeral, automated test, unsupported build, locked, denied,
    /// unknown state, or already auto-prompted once).
    case skip
}

/// Pure, deterministic decision policy for post-login notification authorization and APNs/badge
/// bootstrap (`FLP-501`).
public enum HCNotificationAutoPromptPolicy {
    public struct Context: Equatable, Sendable {
        public let isAuthenticated: Bool
        public let isDemoAccount: Bool
        public let isAutomatedTestProcess: Bool
        public let isBuildPushCapable: Bool
        public let isNotificationCenterAvailable: Bool
        public let isAppLocked: Bool
        public let authorizationState: APNsPushCenter.AuthorizationState
        public let hasAutoPrompted: Bool

        public init(
            isAuthenticated: Bool,
            isDemoAccount: Bool,
            isAutomatedTestProcess: Bool,
            isBuildPushCapable: Bool,
            isNotificationCenterAvailable: Bool,
            isAppLocked: Bool = false,
            authorizationState: APNsPushCenter.AuthorizationState,
            hasAutoPrompted: Bool
        ) {
            self.isAuthenticated = isAuthenticated
            self.isDemoAccount = isDemoAccount
            self.isAutomatedTestProcess = isAutomatedTestProcess
            self.isBuildPushCapable = isBuildPushCapable
            self.isNotificationCenterAvailable = isNotificationCenterAvailable
            self.isAppLocked = isAppLocked
            self.authorizationState = authorizationState
            self.hasAutoPrompted = hasAutoPrompted
        }
    }

    public static func decide(_ context: Context) -> HCNotificationAutoPromptAction {
        guard context.isAuthenticated,
              !context.isDemoAccount,
              !context.isAutomatedTestProcess,
              context.isBuildPushCapable,
              context.isNotificationCenterAvailable,
              !context.isAppLocked else {
            return .skip
        }

        switch context.authorizationState {
        case .notDetermined:
            return context.hasAutoPrompted ? .skip : .requestPermissionAndRegister
        case .authorized, .provisional:
            return .registerAndSyncSilently
        case .denied, .unknown:
            return .skip
        }
    }

    /// True when the current process runs under XCTest or XCUITest so a system notification alert
    /// can never block automated tests.
    public static func isAutomatedTestProcess(
        arguments: [String] = ProcessInfo.processInfo.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if environment["XCTestConfigurationFilePath"]?.isEmpty == false { return true }
        if environment["XCTestSessionIdentifier"]?.isEmpty == false { return true }
        if environment["XCTestBundlePath"]?.isEmpty == false { return true }
        if environment["HC_UITEST_SILENCE_CONSOLE"] == "1" { return true }
        if let dyld = environment["DYLD_INSERT_LIBRARIES"],
           dyld.localizedCaseInsensitiveContains("XCTTargetBootstrapInject") {
            return true
        }
        if arguments.contains("--uitesting") || arguments.contains("--reset-auth") {
            return true
        }
        return false
    }

    /// True when notification authorization is `.authorized` and the user has never explicitly
    /// written `happyclaw.pending_badge_enabled.v1` (neither disabled `false` nor already set `true`).
    public static func shouldAutoEnablePendingBadge(
        authorizationState: APNsPushCenter.AuthorizationState,
        storedPendingBadgePreference: Bool?
    ) -> Bool {
        guard authorizationState == .authorized else { return false }
        return storedPendingBadgePreference == nil
    }

    public static func hasAutoPrompted(in userDefaults: UserDefaults) -> Bool {
        userDefaults.hcPref(PersistenceDefaultsKeys.hasAutoPromptedNotificationPermission)
    }

    public static func markAutoPrompted(in userDefaults: UserDefaults) {
        userDefaults.hcSetPref(true, for: PersistenceDefaultsKeys.hasAutoPromptedNotificationPermission)
    }

    public static func storedPendingBadgePreference(in userDefaults: UserDefaults) -> Bool? {
        userDefaults.hcPref(PersistenceDefaultsKeys.pendingBadgeEnabled)
    }
}
