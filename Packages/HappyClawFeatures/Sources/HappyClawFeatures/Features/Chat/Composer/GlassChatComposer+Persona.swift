import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit
#if canImport(UIKit)
import UIKit
#endif

// Composer pieces whose interaction follows nwverse/persona's shell composer (MIT License,
// Copyright (c) 2026 nwverse): the held mic with slide-up lock, the reply bar fused into the
// card's top edge, the hide-keyboard button and the long-draft page editor. Behaviour and
// numbers only; no code was copied.

/// The mic held down: dictating while held, or locked on by sliding up (a tap then ends it).
enum HCMicHoldPhase: Equatable {
    case idle, holding, locked

    /// How long the finger rests before a press counts as a hold rather than a tap.
    static let minimumHold: Double = 0.3
    /// How far up the finger slides to lock dictation on.
    static let lockDistance: CGFloat = 60
}

/// When a draft is long enough to offer the full-page editor.
enum HCComposerPagePolicy {
    static let minimumLines = 4
    static let minimumCharacters = 160

    static func offersPage(_ text: String) -> Bool {
        var lines = 1
        var count = 0
        for ch in text {
            count += 1
            if ch.isNewline {
                lines += 1
                if lines >= minimumLines { return true }
            }
            if count >= minimumCharacters { return true }
        }
        return false
    }

    /// Room the field keeps free at its trailing edge for the expand button.
    static let reservedTrailing: CGFloat = 30
}

extension GlassChatComposer {
    // MARK: Reply bar

    func replyQuoteBar(_ replying: ChatMessage) -> some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 2, style: .continuous)
                .fill(palette.accent)
                .frame(width: 3, height: 30)
            VStack(alignment: .leading, spacing: 1) {
                Text(HCWorkItemReportCardPolicy.quoteBannerTitle(for: replying))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.accent)
                Text(replying.content.replacingOccurrences(of: "\n", with: " "))
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 4)
            Button {
                HCHaptics.light()
                withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                    scene.replyingToMessage = nil
                }
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.body)
                    .foregroundStyle(palette.textMuted)
                    .frame(width: HCComposerHitTarget.minimum, height: HCComposerHitTarget.minimum)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -8)
            .accessibilityLabel("取消引用")
        }
        .padding(.leading, 10)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(palette.isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04))
        )
    }

    // MARK: Hide keyboard

    var dismissKeyboardButton: some View {
        Button {
            HCHaptics.light()
            releasePostSendCardHold()
            isComposerFocused.wrappedValue = false
            #if canImport(UIKit)
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            #endif
        } label: {
            Image(systemName: "keyboard.chevron.compact.down")
                .hcScaledFont(size: 20, weight: .medium)
                .foregroundStyle(palette.textPrimary.opacity(0.78))
                .frame(width: HCComposerHitTarget.minimum, height: HCComposerHitTarget.minimum)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("收起键盘")
    }

    // MARK: Page editor

    var expandToPageButton: some View {
        Button {
            HCHaptics.light()
            showPageEditor = true
        } label: {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .hcScaledFont(size: 14, weight: .semibold)
                .foregroundStyle(palette.textSecondary)
                .frame(width: HCComposerHitTarget.minimum, height: HCComposerHitTarget.minimum)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.top, -2)
        .accessibilityLabel("全屏编辑")
    }

    // MARK: Mic

    func toggleDictation() {
        voiceDictation.toggle(environment: scene.environment, scene: scene, currentText: scene.composerText) { nextText in
            scene.composerText = nextText
        }
    }

    /// Tap: start or stop dictation. Hold: dictate while held, release to transcribe;
    /// slide up while holding to lock it on.
    var micControl: some View {
        let hold = LongPressGesture(minimumDuration: HCMicHoldPhase.minimumHold)
            .sequenced(before: DragGesture(minimumDistance: 0))
            .onChanged { value in
                guard case let .second(true, drag) = value else { return }
                if micHold == .idle {
                    micHold = .holding
                    HCHaptics.medium()
                    if voiceDictation.state == .idle { toggleDictation() }
                }
                if micHold == .holding, let drag, drag.translation.height < -HCMicHoldPhase.lockDistance {
                    micHold = .locked
                    HCHaptics.success()
                }
            }
            .onEnded { _ in
                guard micHold == .holding else { return }
                micHold = .idle
                if voiceDictation.isRecording || voiceDictation.state == .requestingPermission { toggleDictation() }
            }
        let tap = TapGesture().onEnded {
            HCHaptics.medium()
            micHold = .idle
            toggleDictation()
        }

        return micFace
            .frame(width: HCComposerHitTarget.minimum, height: HCComposerHitTarget.minimum)
            .contentShape(Circle())
            .offset(y: micHold == .holding ? -6 : 0)
            .scaleEffect(micHold == .holding ? 1.15 : 1)
            .animation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion), value: micHold)
            .gesture(hold.exclusively(before: tap))
            .onChange(of: voiceDictation.state) { _, state in
                if state == .idle || state == .transcribing { micHold = .idle }
            }
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(voiceDictation.isRecording ? "停止并转写语音" : (voiceDictation.state != .idle ? "取消语音输入" : "语音输入（按住说话，上滑锁定）"))
            .accessibilityAction { toggleDictation() }
    }

    @ViewBuilder
    private var micFace: some View {
        if voiceDictation.isTranscribing {
            ProgressView()
                .controlSize(.small)
                .tint(palette.accent)
                .frame(width: HCComposerMetrics.well, height: HCComposerMetrics.well)
        } else {
            Image(systemName: voiceDictation.isRecording ? (micHold == .locked ? "stop.fill" : "waveform") : "mic")
                .hcScaledFont(size: voiceDictation.isRecording ? 15 : 21, weight: .medium)
                .foregroundStyle(voiceDictation.isRecording ? .white : palette.textPrimary.opacity(0.78))
                .hcSymbolPulse(isActive: voiceDictation.isRecording)
                .frame(width: HCComposerMetrics.well, height: HCComposerMetrics.well)
                .background(Circle().fill(voiceDictation.isRecording ? palette.danger : Color.clear))
        }
    }

    /// What the recording bar says about the hold.
    var micHoldHint: String? {
        switch micHold {
        case .idle: return nil
        case .holding: return "松开转写 · 上滑锁定"
        case .locked: return "已锁定 · 轻点停止"
        }
    }

    // MARK: Voice engine (was the mic's context menu; the mic's long press now dictates)

    @ViewBuilder
    var voiceEngineMenu: some View {
        Menu {
            if let degraded = HCVoiceEngineAvailability.evaluate(
                engine: scene.environment.voicePreferences.engine,
                serverConfigured: scene.accountSession?.voiceTranscriptionStatus.configured == true
            ).detail {
                Section { Label(degraded, systemImage: "exclamationmark.triangle") }
            }
            ForEach(HCVoiceEngine.allCases) { engine in
                Button {
                    HCHaptics.selection()
                    scene.environment.voicePreferences.engine = engine
                    store.showToast("已切换语音引擎：\(engine.displayName)")
                } label: {
                    if scene.environment.voicePreferences.engine == engine {
                        Label(engine.displayName, systemImage: "checkmark")
                    } else {
                        Label(engine.displayName, systemImage: engine.systemImage)
                    }
                }
            }
            Divider()
            Button {
                scene.openPlatformDestination(.voiceInput)
            } label: {
                Label("语音设置…", systemImage: "slider.horizontal.3")
            }
        } label: {
            Label("语音识别引擎", systemImage: "waveform")
        }
    }
}

/// The long draft on a full page: the same text as the composer, Collapse and Send in the bar.
struct ComposerPageEditor: View {
    @Binding var text: String
    var placeholder: String
    var canSend: Bool
    var send: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.hcPalette) private var palette
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            // A vertical TextField draws its own placeholder exactly where the text starts
            // (the hand-placed placeholder over a TextEditor sat a few points off).
            ScrollView {
                TextField(placeholder, text: $text, axis: .vertical)
                    .font(.body)
                    .foregroundStyle(palette.textPrimary)
                    .focused($focused)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .scrollDismissesKeyboard(.interactively)
                .background(palette.canvas)
                .navigationTitle("编辑消息")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button { dismiss() } label: {
                            Image(systemName: "arrow.down.right.and.arrow.up.left")
                        }
                        .accessibilityLabel("收起")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(action: send) {
                            Image(systemName: "arrow.up")
                                .fontWeight(.bold)
                        }
                        .disabled(!canSend)
                        .keyboardShortcut(.return, modifiers: .command)
                        .accessibilityLabel("发送")
                    }
                }
        }
        .presentationDetents([.large])
        .onAppear { focused = true }
    }
}

extension GlassChatComposer {
    /// 排队 / 插队 as a labelled capsule. Tap toggles; the send button's long press sends one
    /// message either way without changing the mode.
    var followUpModeToggle: some View {
        let steer = scene.composerFollowUpMode == .steer
        return Button {
            HCHaptics.selection()
            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                scene.composerFollowUpMode = steer ? .queue : .steer
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: steer ? "bolt.fill" : "clock.arrow.circlepath")
                    .hcScaledFont(size: 12, weight: .semibold)
                    .hcSymbolReplace()
                Text(steer ? "插队" : "排队")
                    .font(.subheadline.weight(.semibold))
                    .contentTransition(.opacity)
            }
            .foregroundStyle(steer ? palette.onAccent : palette.textSecondary)
            .padding(.horizontal, 11)
            .frame(height: 34)
            .background(
                Capsule().fill(steer ? palette.accent : (palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)))
            )
            .frame(minHeight: HCComposerHitTarget.minimum)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .padding(.trailing, 2)
        .accessibilityLabel(steer ? "发送方式：插队，打断当前回复" : "发送方式：排队，等当前回复结束")
        .accessibilityHint("轻点切换")
    }
}
