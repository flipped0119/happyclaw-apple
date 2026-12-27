import Foundation
import HappyClawCore
import HappyClawKit
import Observation
@preconcurrency import UserNotifications

#if os(iOS)
import UIKit
#endif

public struct PushDeepLinkTarget: Sendable, Equatable {
    public let workspaceJid: String
    public let sessionId: String?

    public init(workspaceJid: String, sessionId: String?) {
        self.workspaceJid = workspaceJid
        self.sessionId = sessionId
    }
}

/// Singleton bridge between UIApplicationDelegate APNs callbacks, UNUserNotificationCenter,
/// and SwiftUI `AppStore`.
@MainActor
@Observable
public final class APNsPushCenter: NSObject {
    public static let shared = APNsPushCenter()

    public enum AuthorizationState: String, Sendable {
        case unknown = "未检查"
        case notDetermined = "未授权"
        case denied = "已在系统设置关闭"
        case authorized = "已授权"
        case provisional = "临时静默授权"
    }

    public enum PrimaryNotificationAction: Equatable, Sendable {
        /// Prompt for system notification authorization for the first time (or unknown initial state).
        case requestPermission
        /// Permission was explicitly denied; system prompt will not reappear, so direct to System Settings.
        case openSystemSettings
        /// Already granted; allow re-syncing the APNs token with the server.
        case resyncToken
    }

    /// Distinguishes never-asked (`.notDetermined`) from denied (`.denied`) so Settings offers
    /// an in-app authorization prompt before iOS Settings even has a Notifications row for the app.
    public enum NotificationPromptPolicy {
        public static func primaryAction(for state: AuthorizationState) -> PrimaryNotificationAction {
            switch state {
            case .authorized, .provisional: .resyncToken
            case .denied: .openSystemSettings
            case .notDetermined, .unknown: .requestPermission
            }
        }

        /// True when authorization just became granted (e.g. the user enabled notifications in
        /// System Settings and returned), so the token should be registered without another tap.
        public static func shouldAutoEnable(from old: AuthorizationState, to new: AuthorizationState) -> Bool {
            // `.unknown` is "not read yet", not a prior state; `.provisional` is left alone because
            // enabling calls requestAuthorization and could raise an alert the user didn't ask for.
            (old == .denied || old == .notDetermined) && new == .authorized
        }

        public static func guidanceText(for state: AuthorizationState) -> String? {
            switch state {
            case .notDetermined:
                return "尚未开启通知权限，轻点下方按钮即可向系统申请并启用远程推送。"
            case .denied:
                return "系统通知权限已关闭，请前往系统设置开启通知后再同步 APNs 令牌。"
            case .authorized, .provisional, .unknown:
                return nil
            }
        }

        /// Deep link to the system Notifications preferences for this app (iOS & macOS).
        @MainActor
        public static var systemNotificationSettingsURL: URL? {
            #if canImport(UIKit)
            return URL(string: UIApplication.openNotificationSettingsURLString)
                ?? URL(string: UIApplication.openSettingsURLString)
            #else
            return URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")
            #endif
        }
    }

    public private(set) var authorizationState: AuthorizationState = .unknown
    public private(set) var deviceTokenHex: String?
    public private(set) var lastRegistrationMessage: String?
    public private(set) var pendingDeepLinkTarget: PushDeepLinkTarget?
    public var onTokenReceived: ((String) -> Void)?
    public var onDeepLinkTapped: ((PushDeepLinkTarget) -> Void)? {
        didSet {
            flushPendingDeepLinkIfNeeded()
        }
    }

    private static let cachedTokenKey = "happyclaw.ios.apns_token.v1"
    nonisolated public static let missingEntitlementMessage =
        "当前构建未包含 APNs 推送签名能力（aps-environment），请安装已开启推送能力的签名版本。"

    private let userDefaults: UserDefaults
    private let infoDictionaryProvider: () -> [String: Any]?
    private let isAppLockedProvider: @MainActor () -> Bool

    public var isBuildPushCapable: Bool {
        HCInfoPlistFlag.isAPNsBuildEnabled(in: infoDictionaryProvider())
    }

    nonisolated public static func isMissingEntitlementError(_ error: any Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == 3000 {
            return true
        }
        if nsError.localizedDescription.localizedCaseInsensitiveContains("aps-environment") {
            return true
        }
        if let debugDescription = nsError.userInfo[NSDebugDescriptionErrorKey] as? String,
           debugDescription.localizedCaseInsensitiveContains("aps-environment") {
            return true
        }
        return false
    }

    public init(
        userDefaults: UserDefaults = .standard,
        infoDictionaryProvider: @escaping () -> [String: Any]? = { Bundle.main.infoDictionary },
        isAppLockedProvider: @escaping @MainActor () -> Bool = { AppLockCoordinator.shared.isLocked }
    ) {
        self.userDefaults = userDefaults
        self.infoDictionaryProvider = infoDictionaryProvider
        self.isAppLockedProvider = isAppLockedProvider
        super.init()
        deviceTokenHex = userDefaults.string(forKey: Self.cachedTokenKey)
    }

    /// Presentation policy for foreground notifications (RFC-0001 #115 / 5.2).
    /// Suppresses `.banner` while App Lock is active so message content is never flashed over
    /// a locked app, while preserving `.list` so redacted notifications still reach Notification Center.
    nonisolated public static func foregroundPresentationOptions(
        isAppLocked: Bool
    ) -> UNNotificationPresentationOptions {
        isAppLocked ? [.list, .badge, .sound] : [.banner, .list, .sound, .badge]
    }

    public func foregroundPresentationOptions() -> UNNotificationPresentationOptions {
        Self.foregroundPresentationOptions(isAppLocked: isAppLockedProvider())
    }

    public func configureNotificationCenterDelegate() {
        guard UserNotificationCenterAvailability.isAvailable() else { return }
        UNUserNotificationCenter.current().delegate = self
        Task { await refreshAuthorizationStatus() }
    }

    public func refreshAuthorizationStatus() async {
        guard UserNotificationCenterAvailability.isAvailable() else {
            authorizationState = .unknown
            return
        }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .notDetermined:
            authorizationState = .notDetermined
        case .denied:
            authorizationState = .denied
        case .authorized, .ephemeral:
            authorizationState = .authorized
        case .provisional:
            authorizationState = .provisional
        @unknown default:
            authorizationState = .unknown
        }
    }

    public func requestAuthorizationAndRegister() async -> Bool {
        guard isBuildPushCapable else {
            lastRegistrationMessage = Self.missingEntitlementMessage
            return false
        }
        guard UserNotificationCenterAvailability.isAvailable() else { return false }
        do {
            let granted = try await UNUserNotificationCenter.current().requestAuthorization(
                options: [.alert, .badge, .sound]
            )
            await refreshAuthorizationStatus()
            if granted {
                #if os(iOS)
                UIApplication.shared.registerForRemoteNotifications()
                #endif
            } else {
                lastRegistrationMessage = "系统未授予通知权限，可在「设置 → 通知 → HappyClaw」开启。"
            }
            return granted
        } catch {
            lastRegistrationMessage = "通知授权请求失败：\(error.localizedDescription)"
            return false
        }
    }

    public func handleRegisteredDeviceToken(_ tokenData: Data) {
        let hex = tokenData.map { String(format: "%02x", $0) }.joined()
        deviceTokenHex = hex
        userDefaults.set(hex, forKey: Self.cachedTokenKey)
        lastRegistrationMessage = "已获取设备 APNs 令牌，正在同步至服务端…"
        onTokenReceived?(hex)
    }

    public func handleRegistrationError(_ error: any Error) {
        if Self.isMissingEntitlementError(error) || !isBuildPushCapable {
            lastRegistrationMessage = Self.missingEntitlementMessage
            return
        }
        lastRegistrationMessage = "APNs 注册未完成：\(error.localizedDescription)"
    }

    public func updateServerRegistrationMessage(_ message: String) {
        lastRegistrationMessage = message
    }

    public var maskedTokenPreview: String {
        guard let token = deviceTokenHex, token.count >= 16 else { return "尚未获取" }
        return "\(token.prefix(8))…\(token.suffix(8))"
    }

    public func handleDeepLinkTarget(_ target: PushDeepLinkTarget) {
        if let handler = onDeepLinkTapped {
            pendingDeepLinkTarget = nil
            handler(target)
        } else {
            pendingDeepLinkTarget = target
        }
    }

    private func flushPendingDeepLinkIfNeeded() {
        guard let handler = onDeepLinkTapped, let target = pendingDeepLinkTarget else { return }
        pendingDeepLinkTarget = nil
        handler(target)
    }

    nonisolated public static func parseDeepLinkTarget(from userInfo: [AnyHashable: Any]) -> PushDeepLinkTarget? {
        let workspaceJid = (userInfo["workspaceJid"] as? String) ?? (userInfo["chatJid"] as? String)
        guard let workspaceJid, !workspaceJid.isEmpty else { return nil }
        let sessionId = (userInfo["sessionId"] as? String) ?? (userInfo["agentId"] as? String)
        return PushDeepLinkTarget(workspaceJid: workspaceJid, sessionId: sessionId)
    }
}

extension APNsPushCenter: UNUserNotificationCenterDelegate {
    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        await MainActor.run {
            self.foregroundPresentationOptions()
        }
    }

    nonisolated public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard let target = Self.parseDeepLinkTarget(from: response.notification.request.content.userInfo) else {
            return
        }
        await self.handleDeepLinkTarget(target)
    }
}
