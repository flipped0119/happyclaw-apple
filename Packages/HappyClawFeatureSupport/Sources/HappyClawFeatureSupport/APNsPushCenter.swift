import Foundation
import HappyClawCore
import HappyClawKit
import Observation
@preconcurrency import UserNotifications

#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

public struct PushDeepLinkTarget: Sendable, Equatable {
    public let workspaceJid: String
    public let sessionId: String?
    public let workItemId: String?

    public init(workspaceJid: String, sessionId: String?, workItemId: String? = nil) {
        self.workspaceJid = workspaceJid
        self.sessionId = sessionId
        self.workItemId = workItemId
    }
}

/// Decoded non-authoritative claims from a self-contained V2 `approvalToken` (`claimsB64.sigB64`).
/// Server remains authoritative for HMAC-SHA256 verification inside `BEGIN IMMEDIATE` (RFC-0002 §2.2).
public struct ParsedWorkItemApprovalTokenClaims: Sendable, Equatable, Decodable {
    public let v: Int
    public let workItemId: String
    public let ver: Int
    public let accountHash: String
    public let bindingId: String
    public let deviceId: String
    public let userId: String
    public let keyGen: Int
    public let exp: Int64

    public init(
        v: Int,
        workItemId: String,
        ver: Int,
        accountHash: String,
        bindingId: String,
        deviceId: String,
        userId: String,
        keyGen: Int,
        exp: Int64
    ) {
        self.v = v
        self.workItemId = workItemId
        self.ver = ver
        self.accountHash = accountHash
        self.bindingId = bindingId
        self.deviceId = deviceId
        self.userId = userId
        self.keyGen = keyGen
        self.exp = exp
    }

    public static func parse(token: String) -> Self? {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else { return nil }
        guard let claimsData = decodeBase64URL(String(parts[0])),
              let claims = try? JSONDecoder().decode(Self.self, from: claimsData),
              claims.v == 2,
              claims.ver >= 1,
              !claims.workItemId.isEmpty,
              !claims.accountHash.isEmpty,
              !claims.bindingId.isEmpty,
              !claims.deviceId.isEmpty else {
            return nil
        }
        return claims
    }

    private static func decodeBase64URL(_ input: String) -> Data? {
        var base64 = input
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder > 0 {
            base64.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: base64)
    }
}

/// Interactive APNs action triggered directly from a work-item approval notification banner.
///
/// Only V2 actions (`HC_WORK_ITEM_APPROVAL_V2` / `HC_APPROVE_WORK_ITEM_V2` / `HC_STOP_WORK_ITEM_V2`)
/// carrying version + self-contained `approvalToken` may invoke `POST /api/work-items/:id/notification-action`.
/// Legacy `WORK_ITEM_APPROVAL` actions (`isVersionedV2 == false`) open work-item detail only.
public struct PushWorkItemActionRequest: Sendable, Equatable {
    public enum Kind: String, Sendable, Equatable {
        case approve
        case stop
    }

    public let workItemId: String
    public let kind: Kind
    public let workspaceJid: String?
    public let sessionId: String?
    public let isVersionedV2: Bool
    public let expectedVersion: Int?
    public let approvalToken: String?
    public let accountHash: String?
    public let bindingTag: String?

    public init(
        workItemId: String,
        kind: Kind,
        workspaceJid: String? = nil,
        sessionId: String? = nil,
        isVersionedV2: Bool = false,
        expectedVersion: Int? = nil,
        approvalToken: String? = nil,
        accountHash: String? = nil,
        bindingTag: String? = nil
    ) {
        self.workItemId = workItemId
        self.kind = kind
        self.workspaceJid = workspaceJid
        self.sessionId = sessionId
        self.isVersionedV2 = isVersionedV2
        self.expectedVersion = expectedVersion
        self.approvalToken = approvalToken
        self.accountHash = accountHash
        self.bindingTag = bindingTag
    }

    public var parsedApprovalTokenClaims: ParsedWorkItemApprovalTokenClaims? {
        guard let approvalToken else { return nil }
        return ParsedWorkItemApprovalTokenClaims.parse(token: approvalToken)
    }

    public var hasCompleteV2Payload: Bool {
        guard isVersionedV2,
              let expectedVersion, expectedVersion >= 1,
              let approvalToken, !approvalToken.isEmpty,
              let accountHash, !accountHash.isEmpty,
              let bindingTag, !bindingTag.isEmpty else {
            return false
        }
        if let claims = ParsedWorkItemApprovalTokenClaims.parse(token: approvalToken) {
            return claims.workItemId == workItemId
                && claims.ver == expectedVersion
                && claims.accountHash == accountHash
        }
        return false
    }
}

public enum HCWorkItemNotificationCategory {
    /// Legacy V1 category identifiers — never registered by V2 clients and never allowed to perform silent writes.
    public static let categoryIdentifier = "WORK_ITEM_APPROVAL"
    public static let approveActionIdentifier = "APPROVE_WORK_ITEM"
    public static let stopActionIdentifier = "STOP_WORK_ITEM"

    /// Independent V2 category identifiers bound exclusively to `POST /api/work-items/:id/notification-action` (RFC-0002 §2.2).
    public static let v2CategoryIdentifier = "HC_WORK_ITEM_APPROVAL_V2"
    public static let v2ApproveActionIdentifier = "HC_APPROVE_WORK_ITEM_V2"
    public static let v2StopActionIdentifier = "HC_STOP_WORK_ITEM_V2"

    public static func categories() -> Set<UNNotificationCategory> {
        let approve = UNNotificationAction(
            identifier: v2ApproveActionIdentifier,
            title: "批准",
            options: [.authenticationRequired]
        )
        let stop = UNNotificationAction(
            identifier: v2StopActionIdentifier,
            title: "停止",
            options: [.authenticationRequired, .destructive]
        )
        let category = UNNotificationCategory(
            identifier: v2CategoryIdentifier,
            actions: [approve, stop],
            intentIdentifiers: [],
            options: []
        )
        return [category]
    }
}

/// Singleton bridge between UIApplicationDelegate APNs callbacks, UNUserNotificationCenter,
/// and SwiftUI `AppStore`.
@MainActor
@Observable
public final class APNsPushCenter: NSObject {
    public static let shared = APNsPushCenter()

    public static var currentPlatform: String {
        #if canImport(UIKit)
        UIDevice.current.userInterfaceIdiom == .pad ? "ipados" : "ios"
        #elseif canImport(AppKit)
        "macos"
        #else
        "ios"
        #endif
    }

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
    public private(set) var lastRegistrationResult: APNsRegistrationResult?
    public private(set) var lastRegistrationMessage: String?
    public private(set) var pendingDeepLinkTarget: PushDeepLinkTarget?
    public private(set) var pendingWorkItemAction: PushWorkItemActionRequest?
    public var onTokenReceived: ((String) -> Void)?
    public var onDeepLinkTapped: ((PushDeepLinkTarget) -> Void)? {
        didSet {
            flushPendingDeepLinkIfNeeded()
        }
    }
    public var onWorkItemAction: ((PushWorkItemActionRequest) async -> Void)? {
        didSet {
            flushPendingWorkItemActionIfNeeded()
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
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.setNotificationCategories(HCWorkItemNotificationCategory.categories())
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
                #if canImport(UIKit)
                UIApplication.shared.registerForRemoteNotifications()
                #elseif canImport(AppKit)
                NSApplication.shared.registerForRemoteNotifications()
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
        if hex != deviceTokenHex { lastRegistrationResult = nil }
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

    public func applyRegistrationResult(_ result: APNsRegistrationResult) {
        lastRegistrationResult = result
        lastRegistrationMessage = result.message
    }

    public func clearServerRegistration() {
        lastRegistrationResult = nil
        lastRegistrationMessage = nil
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

    public func handleWorkItemAction(_ action: PushWorkItemActionRequest) async {
        if let handler = onWorkItemAction {
            pendingWorkItemAction = nil
            await handler(action)
        } else {
            pendingWorkItemAction = action
        }
    }

    private func flushPendingWorkItemActionIfNeeded() {
        guard let handler = onWorkItemAction, let action = pendingWorkItemAction else { return }
        pendingWorkItemAction = nil
        Task { @MainActor in
            await handler(action)
        }
    }

    nonisolated private static func trimmedString(_ value: Any?) -> String? {
        guard let raw = value as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    nonisolated private static func firstPayloadString(in userInfo: [AnyHashable: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = trimmedString(userInfo[key]) { return value }
        }
        return nil
    }

    nonisolated private static func firstPayloadInt(in userInfo: [AnyHashable: Any], keys: [String]) -> Int? {
        for key in keys {
            if let numVal = userInfo[key] as? NSNumber {
                guard CFGetTypeID(numVal) != CFBooleanGetTypeID() else { continue }
                return numVal.intValue
            }
            if let intVal = userInfo[key] as? Int {
                return intVal
            }
            if let strVal = trimmedString(userInfo[key]), let parsed = Int(strVal) {
                return parsed
            }
        }
        return nil
    }

    nonisolated public static func parseWorkItemAction(
        actionIdentifier: String,
        userInfo: [AnyHashable: Any]
    ) -> PushWorkItemActionRequest? {
        let kind: PushWorkItemActionRequest.Kind
        let isVersionedV2: Bool
        switch actionIdentifier {
        case HCWorkItemNotificationCategory.v2ApproveActionIdentifier:
            kind = .approve
            isVersionedV2 = true
        case HCWorkItemNotificationCategory.v2StopActionIdentifier:
            kind = .stop
            isVersionedV2 = true
        case HCWorkItemNotificationCategory.approveActionIdentifier:
            kind = .approve
            isVersionedV2 = false
        case HCWorkItemNotificationCategory.stopActionIdentifier:
            kind = .stop
            isVersionedV2 = false
        default:
            return nil
        }
        guard let workItemId = firstPayloadString(in: userInfo, keys: ["workItemId", "work_item_id"]) else {
            return nil
        }
        let workspaceJid = firstPayloadString(in: userInfo, keys: ["workspaceJid", "workspace_jid", "chatJid", "chat_jid"])
        let sessionId = firstPayloadString(in: userInfo, keys: ["sessionId", "session_id", "agentId", "agent_id"])
        guard isVersionedV2 else {
            return PushWorkItemActionRequest(
                workItemId: workItemId,
                kind: kind,
                workspaceJid: workspaceJid,
                sessionId: sessionId,
                isVersionedV2: false
            )
        }
        let expectedVersion = firstPayloadInt(in: userInfo, keys: ["expectedVersion", "expected_version"])
        let approvalToken = firstPayloadString(in: userInfo, keys: ["approvalToken", "approval_token"])
        let accountHash = firstPayloadString(in: userInfo, keys: ["accountHash", "account_hash"])
        let bindingTag = firstPayloadString(in: userInfo, keys: ["bindingTag", "binding_tag"])
        return PushWorkItemActionRequest(
            workItemId: workItemId,
            kind: kind,
            workspaceJid: workspaceJid,
            sessionId: sessionId,
            isVersionedV2: true,
            expectedVersion: expectedVersion,
            approvalToken: approvalToken,
            accountHash: accountHash,
            bindingTag: bindingTag
        )
    }

    nonisolated public static func parseDeepLinkTarget(from userInfo: [AnyHashable: Any]) -> PushDeepLinkTarget? {
        let workItemId = firstPayloadString(in: userInfo, keys: ["workItemId", "work_item_id"])
        let workspaceJid = firstPayloadString(in: userInfo, keys: ["workspaceJid", "workspace_jid", "chatJid", "chat_jid"]) ?? ""
        let sessionId = firstPayloadString(in: userInfo, keys: ["sessionId", "session_id", "agentId", "agent_id"])
        guard !workspaceJid.isEmpty || workItemId != nil else { return nil }
        return PushDeepLinkTarget(workspaceJid: workspaceJid, sessionId: sessionId, workItemId: workItemId)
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
        let userInfo = response.notification.request.content.userInfo
        if let action = Self.parseWorkItemAction(actionIdentifier: response.actionIdentifier, userInfo: userInfo) {
            await self.handleWorkItemAction(action)
            return
        }
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let target = Self.parseDeepLinkTarget(from: userInfo) else {
            return
        }
        await self.handleDeepLinkTarget(target)
    }
}
