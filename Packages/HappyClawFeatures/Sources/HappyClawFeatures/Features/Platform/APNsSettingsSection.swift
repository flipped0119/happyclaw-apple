import SwiftUI
import HappyClawKit
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport

/// Settings section displaying truthful APNs push status and `.notDetermined` vs `.denied` actions.
/// Refreshes authorization status whenever the scene returns to `.active` (e.g. after returning from
/// System Settings) via `\.hcScenePhase` without adding any direct `@Environment(\.scenePhase)` observer.
struct APNsSettingsSection: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.hcScenePhase) private var scenePhase
    @Binding var isSendingTestPush: Bool
    @State private var isRefreshingStatus = false

    @State private var serverStatus: APNsServerStatus?
    @State private var serverLoadError: String?
    @State private var statusRequest = UUID()

    private var pushCenter: APNsPushCenter { APNsPushCenter.shared }

    private func refreshServerStatus() async {
        guard let account = environment.currentSession, account.store === store else { return }
        let request = UUID()
        statusRequest = request
        let result = await account.fetchAPNsServerStatus()
        guard !Task.isCancelled, statusRequest == request, environment.currentSession === account else { return }
        switch result {
        case .available(let status):
            serverStatus = status
            serverLoadError = nil
        case .unsupported:
            serverStatus = nil
            serverLoadError = nil
        case .failed(let detail):
            serverStatus = nil
            serverLoadError = detail
        }
    }

    var body: some View {
        let health = APNsPushHealthPresentation.make(
            authorizationState: pushCenter.authorizationState, hasDeviceToken: pushCenter.deviceTokenHex != nil,
            isBuildPushCapable: pushCenter.isBuildPushCapable, lastRegistration: pushCenter.lastRegistrationResult,
            serverStatus: serverStatus, serverLoadError: serverLoadError
        )
        let promptAction = APNsPushCenter.NotificationPromptPolicy.primaryAction(for: pushCenter.authorizationState)
        Group {
            Section {
            LabeledContent("推送状态") {
                HCStatusBadge(health.statusTitle, tone: health.statusTone, showDot: true)
            }
            if let guidance = APNsPushCenter.NotificationPromptPolicy.guidanceText(for: pushCenter.authorizationState) {
                Text(guidance)
                    .hcFont(.caption)
                    .foregroundStyle(promptAction == .openSystemSettings ? palette.warning : palette.textSecondary)
            }
            if let notice = health.reassignmentNotice {
                Label(notice, systemImage: "person.crop.circle.badge.checkmark")
                    .hcFont(.caption)
                    .foregroundStyle(palette.accent)
            }
            if let detail = health.diagnosticDetail {
                Text(detail).hcFont(.caption).foregroundStyle(palette.warning)
            }
            switch promptAction {
            case .openSystemSettings:
                if let settingsURL = APNsPushCenter.NotificationPromptPolicy.systemNotificationSettingsURL {
                    Link(destination: settingsURL) {
                        Label("前往系统设置开启通知", systemImage: "gear")
                    }
                    .frame(minHeight: 44)
                }
                Button {
                    guard !isRefreshingStatus else { return }
                    isRefreshingStatus = true
                    Task {
                        defer { isRefreshingStatus = false }
                        await pushCenter.refreshAuthorizationStatus()
                        if let account = environment.currentSession, account.store === store {
                            environment.reconcileNotificationAuthorizationState(pushCenter.authorizationState, for: account)
                        }
                        if pushCenter.authorizationState == .authorized || pushCenter.authorizationState == .provisional {
                            if let account = environment.currentSession, account.store === store {
                                _ = await environment.enableManualAPNsPushNotifications(for: account)
                            } else {
                                await store.enableAPNsPushNotifications()
                            }
                        }
                        await refreshServerStatus()
                    }
                } label: {
                    Label(isRefreshingStatus ? "正在检查通知权限…" : "刷新通知状态", systemImage: "arrow.clockwise")
                }
                .disabled(isRefreshingStatus)
            case .requestPermission, .resyncToken:
                Button {
                    Task {
                        if promptAction == .requestPermission {
                            HCNotificationAutoPromptPolicy.markAutoPrompted(in: environment.userDefaults)
                        }
                        if let account = environment.currentSession, account.store === store {
                            _ = await environment.enableManualAPNsPushNotifications(for: account)
                        } else {
                            await store.enableAPNsPushNotifications()
                        }
                        await refreshServerStatus()
                    }
                } label: {
                    Label(promptAction == .requestPermission ? "开启通知与 APNs 推送" : "重新同步 APNs 令牌",
                          systemImage: "bell.badge")
                }
            }
            if pushCenter.deviceTokenHex != nil {
                Button {
                    guard !isSendingTestPush, let account = environment.currentSession else { return }
                    isSendingTestPush = true
                    Task {
                        defer { isSendingTestPush = false }
                        await account.sendTestAPNsPush()
                        await refreshServerStatus()
                    }
                } label: {
                    Label(isSendingTestPush ? "正在发送测试推送…" : "发送测试推送", systemImage: "paperplane")
                }
                .disabled(isSendingTestPush)
            }
            DisclosureGroup("推送诊断与令牌") {
                LabeledContent("通知权限", value: pushCenter.authorizationState.rawValue)
                LabeledContent("设备令牌", value: pushCenter.maskedTokenPreview)
                if health.showsServerSection {
                    if let mode = health.channelModeLabel { LabeledContent("推送通道", value: mode) }
                    if let policy = health.previewPolicyLabel { LabeledContent("通知隐私", value: policy) }
                    if let count = health.deviceCountLabel { LabeledContent("已注册设备", value: count) }
                    if let delivery = health.lastDeliveredLabel { LabeledContent("最近送达", value: delivery) }
                }
                if let statusMsg = pushCenter.lastRegistrationMessage, statusMsg != health.diagnosticDetail,
                   statusMsg != pushCenter.lastRegistrationResult?.message {
                    Text(statusMsg)
                        .hcFont(.caption)
                        .foregroundStyle(palette.textSecondary)
                }
                if let token = pushCenter.deviceTokenHex {
                    Button {
                        HCClipboard.copy(token)
                        store.showToast("已复制 APNs 设备令牌")
                    } label: {
                        Label("复制设备令牌（调试用）", systemImage: "doc.on.doc")
                    }
                }
            }
        } header: {
            Text("APNs 远程推送")
        } footer: {
            Text("开启后将在长任务完成或需要回答 AskUserQuestion 时通过 APNs 唤醒设备并直达目标会话。")
        }
        LiveActivitySettingsSection()
        }
        .task(id: environment.currentSession?.id) {
            serverStatus = nil
            serverLoadError = nil
            await pushCenter.refreshAuthorizationStatus()
            if let account = environment.currentSession, account.store === store {
                environment.reconcileNotificationAuthorizationState(pushCenter.authorizationState, for: account)
            }
            await refreshServerStatus()
        }
        .onChange(of: scenePhase) { oldPhase, newPhase in
            guard oldPhase != .active, newPhase == .active else { return }
            Task {
                let before = pushCenter.authorizationState
                await pushCenter.refreshAuthorizationStatus()
                if let account = environment.currentSession, account.store === store {
                    environment.reconcileNotificationAuthorizationState(pushCenter.authorizationState, for: account)
                }
                if APNsPushCenter.NotificationPromptPolicy.shouldAutoEnable(from: before, to: pushCenter.authorizationState) {
                    if let account = environment.currentSession, account.store === store {
                        _ = await environment.enableManualAPNsPushNotifications(for: account)
                    } else {
                        await store.enableAPNsPushNotifications()
                    }
                }
                await refreshServerStatus()
            }
        }
    }
}
