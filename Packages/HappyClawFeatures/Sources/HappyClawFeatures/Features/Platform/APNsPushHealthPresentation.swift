import Foundation
import HappyClawCore
import HappyClawDesignSystem
import HappyClawFeatureSupport
import HappyClawKit

public struct APNsPushHealthPresentation: Sendable, Equatable {
    public enum Level: Sendable, Equatable {
        case healthy, warning, unavailable, notAsked, unknown
    }

    public let level: Level
    public let statusTitle: String
    public let statusTone: HCStatusTone
    public let channelModeLabel: String?
    public let previewPolicyLabel: String?
    public let deviceCountLabel: String?
    public let lastDeliveredLabel: String?
    public let reassignmentNotice: String?
    public let diagnosticDetail: String?
    public let showsServerSection: Bool

    public static func make(
        authorizationState: APNsPushCenter.AuthorizationState, hasDeviceToken: Bool,
        isBuildPushCapable: Bool, lastRegistration: APNsRegistrationResult?,
        serverStatus: APNsServerStatus?, serverLoadError: String?
    ) -> Self {
        // A current account status supersedes a previous registration's configuration snapshot.
        let configured = serverStatus?.available ?? lastRegistration?.serverConfigured
        let diagnosis: (Level, String, HCStatusTone, String?)
        if !isBuildPushCapable {
            diagnosis = (.unavailable, "构建不支持推送", .danger, APNsPushCenter.missingEntitlementMessage)
        } else if authorizationState == .notDetermined || authorizationState == .unknown {
            diagnosis = (.notAsked, "待授权", .neutral, nil)
        } else if authorizationState == .denied {
            diagnosis = (.unavailable, "通知已关闭", .danger, nil)
        } else if configured == false {
            diagnosis = (.warning, "服务端未配置", .warning, "设备令牌无法用于推送，请联系管理员配置 APNs。")
        } else if !hasDeviceToken {
            diagnosis = (.warning, "等待设备令牌", .warning, "请重新同步 APNs 令牌。")
        } else if let serverLoadError {
            diagnosis = (.unknown, "暂时无法检查", .neutral, "获取推送状态失败，\(serverLoadError)")
        } else if serverStatus?.available == true && serverStatus?.deviceCount == 0 {
            diagnosis = (.warning, "当前账号未登记设备", .warning, "请点击「重新同步 APNs 令牌」将当前设备绑定到此账号。")
        } else if lastRegistration?.serverAccepted == false {
            diagnosis = (.warning, "令牌未同步", .warning, lastRegistration?.message)
        } else if configured == true {
            diagnosis = (.healthy, "推送已启用", .success, nil)
        } else {
            diagnosis = (.unknown, "通知已授权", .neutral, nil)
        }

        let mode = serverStatus?.mode ?? lastRegistration?.mode
        let channel: String? = switch mode {
        case "direct": "APNs 直连"
        case "relay": "中继转发"
        default: mode
        }
        let policy: Bool?
        if let serverStatus {
            policy = serverStatus.reportsPreviewPolicy ? serverStatus.hidePreview : nil
        } else {
            policy = lastRegistration?.hidePreview
        }
        let preview: String?
        if configured != false, let policy {
            preview = policy ? "中继已隐藏通知预览" : "显示通知预览"
        } else {
            preview = nil
        }
        return Self(
            level: diagnosis.0, statusTitle: diagnosis.1, statusTone: diagnosis.2,
            channelModeLabel: configured == false ? "未配置" : channel,
            previewPolicyLabel: preview,
            deviceCountLabel: serverStatus.map { "\($0.deviceCount) 台设备" },
            lastDeliveredLabel: serverStatus.flatMap(lastDelivery),
            reassignmentNotice: lastRegistration?.serverAccepted == true && lastRegistration?.replacedPreviousAccount == true
                ? "此设备已从旧账号改绑到当前账号，后续通知将仅推送给当前账号。" : nil,
            diagnosticDetail: diagnosis.3,
            showsServerSection: serverStatus != nil || serverLoadError != nil
        )
    }

    private static func lastDelivery(_ status: APNsServerStatus) -> String? {
        let latest = status.devices.compactMap(\.lastSuccessAt).compactMap { timestamp in
            HCISO8601.date(from: timestamp).map { (date: $0, timestamp: timestamp) }
        }.max { $0.date < $1.date }
        if let latest { return LocalDateTimeFormatter.string(from: latest.timestamp) }
        return status.deviceCount > 0 ? "尚无送达记录" : nil
    }
}
