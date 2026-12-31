import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport

/// Settings section surfacing Apple Intelligence on-device assistance status,
/// user toggle, privacy boundary, and an offline trial polish action.
struct OnDeviceIntelligenceSettingsSection: View {
    var service: HCOnDeviceIntelligenceService = .shared

    @Environment(\.hcPalette) private var palette
    @Environment(\.hcScenePhase) private var scenePhase

    @State private var availability: HCOnDeviceModelAvailability = .unsupportedOS
    @State private var isTestingPolish = false
    @State private var trialTask: Task<Void, Never>?
    @State private var trialResult: HCPromptPolishResult?
    @State private var trialErrorMessage: String?

    private static let trialSampleDraft =
        "帮我查下 `Packages/HappyClawSession` 里 sync 逻辑，切后台回来偶尔会多拉一次，顺便写个单测验证下。"

    private var canRunTrial: Bool {
        service.preferences.isEnabled && availability == .available
    }

    var body: some View {
        @Bindable var preferences = service.preferences

        Section {
            Toggle(isOn: $preferences.isEnabled) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Apple Intelligence 端侧辅助")
                        Text("离线提供会话标题建议与聊天草稿润色")
                            .hcFont(.caption)
                            .foregroundStyle(palette.textSecondary)
                    }
                } icon: {
                    Image(systemName: "sparkles")
                }
            }
            .onChange(of: preferences.isEnabled) { _, enabled in
                HCHaptics.selection()
                if !enabled {
                    cancelTrial()
                }
            }

            LabeledContent("端侧模型状态") {
                HCStatusBadge(
                    statusBadgeTitle(enabled: preferences.isEnabled),
                    tone: statusBadgeTone(enabled: preferences.isEnabled),
                    showDot: true
                )
            }

            Text(availability.statusDetail)
                .hcFont(.caption)
                .foregroundStyle(
                    availability == .appleIntelligenceNotEnabled ? palette.warning : palette.textSecondary
                )

            HStack(spacing: 12) {
                Button {
                    runTrialPolish()
                } label: {
                    HStack(spacing: 6) {
                        if isTestingPolish {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "wand.and.sparkles")
                        }
                        Text(isTestingPolish ? "正在本机试测润色…" : "试测端侧润色")
                    }
                }
                .disabled(!canRunTrial || isTestingPolish)

                if isTestingPolish {
                    Spacer(minLength: 8)
                    Button("取消", role: .cancel) {
                        HCHaptics.light()
                        cancelTrial()
                    }
                    .foregroundStyle(palette.textSecondary)
                }
            }

            if let trialResult {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(palette.success)
                        Text(trialResult.summaryOfChanges)
                            .hcFont(.caption)
                            .foregroundStyle(palette.textSecondary)
                    }
                    Text(trialResult.polishedText)
                        .hcFont(.meta)
                        .foregroundStyle(palette.textPrimary)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(palette.surface.opacity(0.7))
                        )
                }
                .padding(.vertical, 2)
            }

            if let trialErrorMessage {
                Text(trialErrorMessage)
                    .hcFont(.caption)
                    .foregroundStyle(palette.warning)
            }
        } header: {
            Text("Apple Intelligence 端侧辅助")
        } footer: {
            Text("纯离线零云端：会话标题建议与草稿润色全部依托本机 Apple Foundation Models 完成，绝不将您的草稿或对话内容发送至 Apple 或任何第三方云端服务器。")
        }
        .listRowBackground(palette.groupedCard)
        .onAppear {
            refreshAvailability()
        }
        .onChange(of: scenePhase) { oldPhase, newPhase in
            guard oldPhase != .active, newPhase == .active else { return }
            refreshAvailability()
        }
        .onDisappear {
            cancelTrial()
        }
    }

    private func refreshAvailability() {
        availability = service.availability()
    }

    private func runTrialPolish() {
        guard canRunTrial, !isTestingPolish else { return }
        HCHaptics.light()
        trialErrorMessage = nil
        isTestingPolish = true
        trialTask?.cancel()
        trialTask = Task { @MainActor in
            defer {
                isTestingPolish = false
                trialTask = nil
            }
            do {
                let result = try await service.polishDraft(Self.trialSampleDraft)
                guard !Task.isCancelled else { return }
                trialResult = result
                HCHaptics.success()
            } catch is CancellationError {
                return
            } catch {
                trialResult = nil
                trialErrorMessage = error.localizedDescription
            }
        }
    }

    private func cancelTrial() {
        trialTask?.cancel()
        trialTask = nil
        isTestingPolish = false
    }

    private func statusBadgeTitle(enabled: Bool) -> String {
        if !enabled && availability == .available {
            return "已关闭"
        }
        return availability.statusTitle
    }

    private func statusBadgeTone(enabled: Bool) -> HCStatusTone {
        guard enabled else {
            return availability == .available ? .neutral : rawStatusTone
        }
        return rawStatusTone
    }

    private var rawStatusTone: HCStatusTone {
        switch availability {
        case .available:
            return .success
        case .modelNotReady:
            return .accent
        case .appleIntelligenceNotEnabled, .unavailable:
            return .warning
        case .deviceNotEligible, .unsupportedOS:
            return .neutral
        }
    }
}
