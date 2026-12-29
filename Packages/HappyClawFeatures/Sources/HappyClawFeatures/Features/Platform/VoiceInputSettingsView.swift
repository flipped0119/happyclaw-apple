import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport

/// Voice input settings: engine choice (server ASR or Apple system dictation), language and
/// hotwords, plus a live recording test bar with audio level meter.
struct VoiceInputSettingsView: View {
    @Environment(AppEnvironment.self) private var environment
    @Environment(\.hcScenePhase) private var scenePhase
    @Environment(\.hcIsSectionActive) private var isSectionActive
    @Environment(\.hcPalette) private var palette
    private let appLock = AppLockCoordinator.shared

    @State private var testDictation = ComposerVoiceDictation()
    @State private var testTranscript: String = ""

    private var serverConfigured: Bool { environment.currentSession?.voiceTranscriptionStatus.configured == true }
    private var serverModel: String? { environment.currentSession?.voiceTranscriptionStatus.model }

    private var serverAvailability: HCVoiceEngineAvailability {
        HCVoiceEngineAvailability.evaluate(engine: .serverAuto, serverConfigured: serverConfigured)
    }

    var body: some View {
        @Bindable var preferences = environment.preferences

        Form {
            // 1. Engine Selector
            Section {
                ForEach(HCVoiceEngine.allCases) { engine in
                    let selected = preferences.voicePreferences.engine == engine
                    Button {
                        HCHaptics.selection()
                        preferences.voicePreferences.engine = engine
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: engine.systemImage)
                                .hcScaledFont(size: 16, weight: .semibold)
                                .foregroundStyle(selected ? palette.accent : palette.textSecondary)
                                .frame(width: 28, height: 28)
                                .background(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .fill(selected ? palette.accentSoft : palette.surface)
                                )

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(engine.displayName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(palette.textPrimary)
                                    if engine == .serverAuto && serverConfigured {
                                        HCStatusBadge(serverModel ?? "已就绪", tone: .success)
                                    } else if engine == .serverAuto, let badge = serverAvailability.badgeText {
                                        HCStatusBadge(badge, tone: .warning)
                                    }
                                }
                                Text(engine.subtitle)
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                            }
                            Spacer()
                            if selected {
                                Image(systemName: "checkmark")
                                    .fontWeight(.semibold)
                                    .foregroundStyle(palette.accent)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            } header: {
                Text("语音识别引擎")
            } footer: {
                if preferences.voicePreferences.engine == .serverAuto {
                    if serverConfigured {
                        Text("当前已自动检测到服务端转写引擎（\(serverModel ?? "qwen3")），聊天点击麦克风即可免配置使用。")
                    } else {
                        Text("\(serverAvailability.detail ?? "服务端未配置语音转写")。服务端开启 HAPPYCLAW_ASR_URL 后自动恢复。")
                    }
                }
            }
            .listRowBackground(palette.groupedCard)

            // 2. Recognition Language & Hotwords
            Section("识别语言与热词") {
                Picker("优先语言", selection: $preferences.voicePreferences.language) {
                    Text("简体中文").tag("zh")
                    Text("自动识别（中/英/日/韩/粤）").tag("auto")
                    Text("English").tag("en")
                }
                TextField("自定义热词提示（如：HappyClaw、SwiftUI、Kubernetes）", text: $preferences.voicePreferences.promptHotwords)
            }
            .listRowBackground(palette.groupedCard)

            // 3. Live Voice Test Bench
            Section("实时试音测试") {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        Button {
                            HCHaptics.medium()
                            if testDictation.state == .idle {
                                testTranscript = ""
                            }
                            testDictation.toggle(environment: environment, currentText: testTranscript) { next in
                                testTranscript = next
                            }
                        } label: {
                            HStack(spacing: 6) {
                                if testDictation.isTranscribing {
                                    ProgressView().controlSize(.small).tint(.white)
                                } else {
                                    Image(systemName: testDictation.isRecording ? "stop.fill" : "mic.fill")
                                }
                                Text(
                                    testDictation.isRecording
                                        ? "停止并识别 (\(testDictation.elapsedSeconds)s)"
                                        : (testDictation.isTranscribing ? "正在转写…" : "点击开始试音")
                                )
                                .font(.subheadline.weight(.semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(Capsule().fill(testDictation.isRecording ? palette.danger : palette.accent))
                        }
                        .buttonStyle(.plain)

                        if testDictation.isRecording {
                            HCLiveAudioWaveform(level: testDictation.audioLevel, color: palette.danger)
                            Spacer()
                            Text(testDictation.activeEngineBadge)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(palette.textSecondary)
                        }
                    }

                    if !testTranscript.isEmpty {
                        Text(testTranscript)
                            .font(palette.proseFont(size: 15))
                            .foregroundStyle(palette.textPrimary)
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(palette.surface))
                    }

                    if let err = testDictation.errorMessage {
                        Button {
                            HCHaptics.light()
                            testDictation.dismissError()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                Text(err)
                                    .multilineTextAlignment(.leading)
                                Spacer(minLength: 4)
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.semibold))
                                    .opacity(0.7)
                            }
                            .font(.caption)
                            .foregroundStyle(palette.danger)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("听写错误：\(err)，轻点关闭")
                    }
                }
                .padding(.vertical, 4)
            }
            .listRowBackground(palette.groupedCard)
        }
        .hcGroupedFormStyle()
        .navigationTitle("语音输入")
        .task(id: environment.currentSession?.id) {
            await environment.currentSession?.refreshVoiceTranscriptionStatus()
        }
        .onChange(of: environment.currentSession?.id) { _, _ in
            testDictation.cancel()
            testTranscript = ""
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { testDictation.cancel() }
        }
        .onChange(of: appLock.isLocked) { _, locked in
            if locked {
                testDictation.cancel()
                testTranscript = ""
            }
        }
        .onChange(of: isSectionActive) { _, active in
            if !active { testDictation.cancel() }
        }
        .onDisappear { testDictation.cancel() }
    }
}


/// Compact 5-bar animated microphone waveform driven by real-time audio RMS level.
struct HCLiveAudioWaveform: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let level: Float
    let color: Color

    private let weights: [CGFloat] = [0.45, 0.85, 1.0, 0.78, 0.5]

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0 ..< weights.count, id: \.self) { idx in
                let h = max(4, min(20, 4 + CGFloat(level) * 16 * weights[idx]))
                Capsule()
                    .fill(color)
                    .frame(width: 3, height: h)
            }
        }
        .frame(height: 20)
        .animation(HCMotion.resolve(HCMotion.audioMeter, reduceMotion: reduceMotion), value: level)
    }
}
