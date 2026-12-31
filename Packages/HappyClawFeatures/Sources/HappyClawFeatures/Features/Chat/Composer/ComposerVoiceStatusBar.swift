import SwiftUI
import HappyClawDesignSystem

/// Isolated 120Hz leaf view for voice dictation error & live recording status.
///
/// Keeping `voiceDictation.audioLevel` (60Hz), `elapsedSeconds` (1Hz), `errorMessage`, and
/// `activeEngineBadge` inside this leaf prevents high-frequency recording ticks from invalidating
/// `GlassChatComposer.body`, its attachment strips, toolbar controls, or `HCComposerTextView.updateUIView`.
struct ComposerVoiceStatusBar: View {
    let voiceDictation: ComposerVoiceDictation
    let micHoldHint: String?

    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if voiceDictation.errorMessage == nil && voiceDictation.state == .idle {
            EmptyView()
        } else {
            VStack(spacing: 6) {
                if let error = voiceDictation.errorMessage {
                    Button {
                        HCHaptics.light()
                        voiceDictation.dismissError()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(.caption.weight(.semibold))
                            Text(error)
                                .font(.caption.weight(.medium))
                                .lineLimit(2)
                                .multilineTextAlignment(.leading)
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.semibold))
                                .opacity(0.75)
                        }
                        .foregroundStyle(palette.danger)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(palette.danger.opacity(palette.isDark ? 0.18 : 0.11))
                                .overlay(
                                    Capsule()
                                        .strokeBorder(palette.danger.opacity(0.28), lineWidth: 0.6)
                                )
                        )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("听写错误：\(error)，轻点关闭")
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                if voiceDictation.state != .idle {
                    HStack(spacing: 8) {
                        if voiceDictation.isRecording {
                            HCLiveAudioWaveform(level: voiceDictation.audioLevel, color: palette.danger)
                            Text("正在录音 · \(voiceDictation.elapsedSeconds)s")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(palette.danger)
                                .fixedSize()
                            if let hint = micHoldHint {
                                Text(hint)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(palette.textSecondary)
                                    .lineLimit(1)
                            }
                        } else {
                            ProgressView()
                                .controlSize(.small)
                                .tint(palette.accent)
                            Text(voiceDictation.state == .requestingPermission ? "正在准备录音…" : "正在转写…")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.accent)
                                .fixedSize()
                        }

                        if !voiceDictation.activeEngineBadge.isEmpty {
                            Text(voiceDictation.activeEngineBadge)
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(palette.surface))
                                .layoutPriority(-1)
                        }

                        Spacer(minLength: 4)

                        Button("取消") {
                            HCHaptics.light()
                            voiceDictation.cancel()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                        .frame(minHeight: 30)
                        .contentShape(Rectangle())
                        .buttonStyle(.plain)
                        .fixedSize()
                        .accessibilityLabel("取消语音录音")
                        .accessibilityIdentifier("voice-dictation-cancel")

                        if voiceDictation.isRecording {
                            Button {
                                HCHaptics.medium()
                                voiceDictation.stopAndTranscribe()
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "stop.fill")
                                        .hcScaledFont(size: 9, weight: .bold)
                                    Text("停止转写")
                                        .font(.caption.weight(.semibold))
                                }
                                .foregroundStyle(Color.white)
                                .padding(.horizontal, 10)
                                .frame(minHeight: 30)
                                .background(Capsule().fill(palette.danger))
                                .contentShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .fixedSize()
                            .accessibilityLabel("停止并转写语音")
                            .accessibilityIdentifier("voice-dictation-stop-transcribe")
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 6)
                    .background(
                        Capsule()
                            .fill(palette.elevated)
                            .overlay(
                                Capsule().strokeBorder(
                                    (voiceDictation.isRecording ? palette.danger : palette.accent).opacity(0.35),
                                    lineWidth: 0.8
                                )
                            )
                    )
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion), value: voiceDictation.errorMessage)
            .animation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion), value: voiceDictation.state)
        }
    }
}
