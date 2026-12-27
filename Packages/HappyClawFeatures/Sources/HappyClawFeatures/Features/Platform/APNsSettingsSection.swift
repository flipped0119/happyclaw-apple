import SwiftUI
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

    private var pushCenter: APNsPushCenter { APNsPushCenter.shared }

    var body: some View {
        let promptAction = APNsPushCenter.NotificationPromptPolicy.primaryAction(for: pushCenter.authorizationState)
        Section {
            LabeledContent("通知权限", value: pushCenter.authorizationState.rawValue)
            LabeledContent("设备令牌", value: pushCenter.maskedTokenPreview)
            if let guidance = APNsPushCenter.NotificationPromptPolicy.guidanceText(for: pushCenter.authorizationState) {
                Text(guidance)
                    .font(.caption)
                    .foregroundStyle(promptAction == .openSystemSettings ? palette.warning : palette.textSecondary)
            }
            if let statusMsg = pushCenter.lastRegistrationMessage {
                Text(statusMsg)
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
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
                        if pushCenter.authorizationState == .authorized || pushCenter.authorizationState == .provisional {
                            await store.enableAPNsPushNotifications()
                        }
                    }
                } label: {
                    Label(isRefreshingStatus ? "正在检查通知权限…" : "刷新通知状态", systemImage: "arrow.clockwise")
                }
                .disabled(isRefreshingStatus)
            case .requestPermission:
                Button {
                    Task { await store.enableAPNsPushNotifications() }
                } label: {
                    Label("开启通知与 APNs 推送", systemImage: "bell.badge")
                }
            case .resyncToken:
                Button {
                    Task { await store.enableAPNsPushNotifications() }
                } label: {
                    Label("重新同步 APNs 令牌", systemImage: "bell.badge")
                }
            }
            if pushCenter.deviceTokenHex != nil {
                Button {
                    guard !isSendingTestPush, let account = environment.currentSession else { return }
                    isSendingTestPush = true
                    Task {
                        defer { isSendingTestPush = false }
                        await account.sendTestAPNsPush()
                    }
                } label: {
                    Label(isSendingTestPush ? "正在发送测试推送…" : "发送测试推送", systemImage: "paperplane")
                }
                .disabled(isSendingTestPush)
            }
            if let token = pushCenter.deviceTokenHex {
                Button {
                    HCClipboard.copy(token)
                    store.showToast("已复制 APNs 设备令牌")
                } label: {
                    Label("复制设备令牌（调试用）", systemImage: "doc.on.doc")
                }
            }
        } header: {
            Text("APNs 远程推送")
        } footer: {
            Text("开启后将在长任务完成或需要回答 AskUserQuestion 时通过 APNs 唤醒设备并直达目标会话。")
        }
        .task { await pushCenter.refreshAuthorizationStatus() }
        .onChange(of: scenePhase) { oldPhase, newPhase in
            guard oldPhase != .active, newPhase == .active else { return }
            Task {
                let before = pushCenter.authorizationState
                await pushCenter.refreshAuthorizationStatus()
                if APNsPushCenter.NotificationPromptPolicy.shouldAutoEnable(from: before, to: pushCenter.authorizationState) {
                    await store.enableAPNsPushNotifications()
                }
            }
        }
    }
}
