import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport

/// Live Activity settings toggle and read-only diagnostic status section (RFC-0002 §3.3).
/// Depends strictly on `AccountSessionLiveActivityHook` and `PreferencesStore.liveActivitiesEnabled`
/// with zero reverse dependency on the iOS host app target or `ActivityKit`.
struct LiveActivitySettingsSection: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.hcPalette) private var palette
    @State private var isReconciling = false

    private var activeSession: AccountSession? {
        environment.currentSession
    }

    private var diagnosticSnapshot: HCLiveActivityDiagnosticSnapshot {
        activeSession?.liveActivityCoordinator?.diagnosticSnapshot ?? .unavailable
    }

    private var activationState: HCDevicePolicyActivationState {
        if let hook = activeSession?.devicePolicyCoordinator {
            return hook.activationState
        }
        return diagnosticSnapshot.activationState
    }

    var body: some View {
        let prefs = environment.preferences
        let snapshot = diagnosticSnapshot
        Section {
            Toggle(isOn: Binding(
                get: { prefs.liveActivitiesEnabled },
                set: { newValue in
                    guard prefs.liveActivitiesEnabled != newValue else { return }
                    HCHaptics.selection()
                    prefs.liveActivitiesEnabled = newValue
                    if let session = activeSession, !session.isClosed {
                        session.taskScope.spawnKeyed("live-activity.preference-toggle") {
                            if let policyHook = session.devicePolicyCoordinator,
                               policyHook.activationState == .bound
                               || policyHook.activationState == .policyApplied
                               || policyHook.activationState == .registered {
                                await policyHook.syncPrivacyPolicyIfNeeded(
                                    reason: "live_activity_toggle"
                                )
                            } else {
                                await session.liveActivityCoordinator?.handlePolicyOrPreferenceChange()
                            }
                        }
                    }
                }
            )) {
                Label("灵动岛与锁屏实时活动", systemImage: "platter.filled.top.iphone")
            }

            LabeledContent("实时活动状态") {
                HCStatusBadge(statusBadgeTitle(for: snapshot, enabled: prefs.liveActivitiesEnabled),
                              tone: statusBadgeTone(for: snapshot, enabled: prefs.liveActivitiesEnabled),
                              showDot: true)
            }

            LabeledContent("设备绑定阶段", value: activationLabel(activationState))

            if snapshot.isSupportedOnPlatform {
                LabeledContent("系统权限", value: snapshot.areActivitiesEnabled ? "已允许" : "已在系统设置关闭")
                LabeledContent("活跃实时活动", value: "\(snapshot.activeActivityCount)")
                LabeledContent("远程启动令牌", value: snapshot.hasPushToStartToken ? "已就绪" : "等待系统下发")
                if let instanceId = snapshot.fleetInstanceID, !instanceId.isEmpty {
                    LabeledContent("当前实例", value: String(instanceId.prefix(8)))
                }
                if let lastReconcileAt = snapshot.lastReconcileAt {
                    LabeledContent("最近对账") {
                        Text(lastReconcileAt, style: .relative)
                            .hcFont(.caption)
                            .foregroundStyle(palette.textSecondary)
                    }
                }
                if let message = snapshot.lastStatusMessage, !message.isEmpty {
                    Text(message)
                        .hcFont(.caption)
                        .foregroundStyle(palette.textSecondary)
                }
                if let hook = activeSession?.liveActivityCoordinator {
                    Button {
                        guard !isReconciling else { return }
                        isReconciling = true
                        Task {
                            defer { isReconciling = false }
                            await hook.startAndReconcile()
                        }
                    } label: {
                        Label(
                            isReconciling ? "正在同步灵动岛状态…" : "重新同步灵动岛状态",
                            systemImage: "arrow.triangle.2.circlepath"
                        )
                    }
                    .disabled(isReconciling)
                }
            } else {
                Text("当前设备或构建未启用 Live Activities 能力；可在开启扩展签名的 iOS 构建中使用灵动岛实时任务投影。")
                    .hcFont(.caption)
                    .foregroundStyle(palette.textSecondary)
            }
        } header: {
            Text("灵动岛与实时活动")
        } footer: {
            Text("开启后可在后台和锁屏通过推送实时查看运行中的会话、Workflow 阶段进度与待人工确认事项；开启应用锁时自动切换为匿名计数展示。")
        }
    }

    private func statusBadgeTitle(
        for snapshot: HCLiveActivityDiagnosticSnapshot,
        enabled: Bool
    ) -> String {
        guard snapshot.isSupportedOnPlatform else { return "不支持" }
        guard enabled else { return "已关闭" }
        guard snapshot.areActivitiesEnabled else { return "系统未开启" }
        if snapshot.activeActivityCount > 0 { return "运行中" }
        return snapshot.hasPushToStartToken ? "待命中" : "准备中"
    }

    private func statusBadgeTone(
        for snapshot: HCLiveActivityDiagnosticSnapshot,
        enabled: Bool
    ) -> HCStatusTone {
        guard snapshot.isSupportedOnPlatform, enabled else { return .neutral }
        guard snapshot.areActivitiesEnabled else { return .warning }
        return snapshot.activeActivityCount > 0 ? .success : .accent
    }

    private func activationLabel(_ state: HCDevicePolicyActivationState) -> String {
        switch state {
        case .created: return "未激活"
        case .authenticated: return "已认证"
        case .bound: return "已绑定设备"
        case .policyApplied: return "策略已同步"
        case .registered: return "已就绪"
        case .legacyConfirmed: return "兼容旧服务端"
        case .revoked: return "已注销"
        }
    }
}
