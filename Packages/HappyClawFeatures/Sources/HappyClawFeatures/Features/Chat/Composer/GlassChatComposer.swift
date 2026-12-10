import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
import HappyClawSession
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif


// MARK: - Floating Liquid Glass Composer Dock

struct GlassChatComposer: View {
    @Environment(AppStore.self) var store
    @Environment(SceneSession.self) var scene
    @Environment(\.hcPalette) var palette
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge
    var isComposerFocused: Binding<Bool>
    var isKeyboardActive: Bool

    @Namespace private var composerActionNS
    @State private var autocompleteSelection = 0
    #if !canImport(UIKit)
    @FocusState private var textFieldFocused: Bool
    #endif
    @State private var showModelPicker = false
    @State private var showPhotoPicker = false
    @State private var selectedPhotoItems: [PhotosPickerItem] = []
    @State private var showFileImporter = false
    // RFC-0003 P0-1: run state derives from the reducer and changes every streaming flush;
    // a leaf observer republishes it so the composer body re-renders only on transitions.
    @State private var runState = ComposerRunState()
    private var voiceDictation: ComposerVoiceDictation { scene.voiceDictation }
    #if os(iOS)
    @State private var showCameraPicker = false
    #endif
    /// Cached `HCClipboard.hasImages`; reading the pasteboard in `body` is a cross-process IPC on
    /// every render (RFC-0003 P0-2). Refreshed on appear, pasteboard changes and app activation.
    @State private var pasteboardHasImages = false

    private func triggerSendDraft(mode: FollowUpMode? = nil) {
        HCHaptics.medium()
        let scope = scene.timingScope
        let priorTailId = scene.activeMessages.last?.id
        let priorFollowUpCount = scene.activeFollowUps.count
        let timingToken = HCInteractionTiming.begin(.messageSend, scope: scope)
        Task {
            let didSend = await scene.sendCurrentDraft(mode: mode)
            let latestTail = scene.activeMessages.last
            if HCInteractionTimingPolicy.shouldCancelMessageSendAfterCompletion(
                didSend: didSend,
                priorTailId: priorTailId,
                currentTailId: latestTail?.id,
                currentTailIsFromAssistant: latestTail?.isFromMe,
                currentTailMatchesLocalDraft: scene.isLocalOutgoingTailMessage(latestTail),
                priorFollowUpCount: priorFollowUpCount,
                currentFollowUpCount: scene.activeFollowUps.count
            ) {
                HCInteractionTiming.cancel(.messageSend, scope: scope, matchingToken: timingToken)
            }
        }
    }

    private var activeModelLabel: String {
        if let selection = scene.activeModelSelection {
            return selection.triggerLabel
        }
        let raw = scene.activeModelSummary.model
        if raw.isEmpty { return "自动模型" }
        if let match = scene.activeModelOptions.first(where: { $0.model == raw }) {
            return match.displayName
        }
        return raw.components(separatedBy: "/").last ?? raw
    }

    private var remainingImageSlots: Int {
        max(1, 10 - scene.composerAttachments.count)
    }

    private func moveCompletion(_ offset: Int) -> KeyPress.Result {
        let options = ComposerAutocompleteOverlay.choices(trigger: ComposerAutocompleteTrigger.detect(in: scene.composerText), store: store, scene: scene)
        guard !options.isEmpty else { return .ignored }
        autocompleteSelection = HCKeyboardSelection.move(autocompleteSelection, by: offset, count: options.count)
        HCHaptics.selection()
        return .handled
    }
    private func applyCompletion() -> Bool {
        guard let trigger = ComposerAutocompleteTrigger.detect(in: scene.composerText) else { return false }
        let options = ComposerAutocompleteOverlay.choices(trigger: trigger, store: store, scene: scene)
        guard options.indices.contains(autocompleteSelection) else { return false }
        let range: Range<String.Index>
        switch trigger { case let .slash(_, r), let .file(_, r): range = r }
        HCHaptics.light()
        scene.composerText.replaceSubrange(range, with: options[autocompleteSelection].replacement)
        return true
    }

    private func trackPasteboardImages() async {
        pasteboardHasImages = HCClipboard.hasImages
        for await _ in HCClipboard.imageAvailabilityChanges() {
            pasteboardHasImages = HCClipboard.hasImages
        }
    }

    var body: some View {
        @Bindable var bindableScene = scene
        let streaming = runState.running
        let stopping = runState.stopping
        let queuedItems = scene.activeFollowUps
        let hasText = !scene.composerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let hasAttachments = !scene.composerAttachments.isEmpty || !scene.composerPastedBlocks.isEmpty
        let canSend = hasText || hasAttachments

        let autocompleteTrigger = ComposerAutocompleteTrigger.detect(in: scene.composerText)

        VStack(spacing: isKeyboardActive ? 0 : 6) {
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
            if let replying = scene.replyingToMessage {
                HStack(spacing: 10) {
                    RoundedRectangle(cornerRadius: 2, style: .continuous)
                        .fill(palette.accent)
                        .frame(width: 3, height: 30)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(replying.isFromMe ? "引用助手回复" : "引用我的消息")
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
                        scene.replyingToMessage = nil
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(palette.textMuted)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("取消引用")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(palette.surface)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .strokeBorder(palette.border.opacity(0.65), lineWidth: 0.7)
                        )
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if voiceDictation.state != .idle {
                HStack(spacing: 10) {
                    if voiceDictation.isRecording {
                        HCLiveAudioWaveform(level: voiceDictation.audioLevel, color: palette.danger)
                        Text("正在录音 · \(voiceDictation.elapsedSeconds)s")
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(palette.danger)
                    } else {
                        ProgressView()
                            .controlSize(.small)
                            .tint(palette.accent)
                        Text(voiceDictation.state == .requestingPermission ? "正在准备录音…" : "正在转写…")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accent)
                    }

                    if !voiceDictation.activeEngineBadge.isEmpty {
                        Text(voiceDictation.activeEngineBadge)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(palette.surface))
                    }

                    Spacer()

                    Button("取消") {
                        HCHaptics.light()
                        voiceDictation.cancel()
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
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

            if let autocompleteTrigger {
                ComposerAutocompleteOverlay(trigger: autocompleteTrigger, selection: autocompleteSelection) { replacement, range in
                    var updated = scene.composerText
                    if range.lowerBound >= updated.startIndex && range.upperBound <= updated.endIndex {
                        updated.replaceSubrange(range, with: replacement)
                        scene.composerText = updated
                    }
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            VStack(alignment: .leading, spacing: 0) {
                if !queuedItems.isEmpty {
                    QueuedFollowUpsPanel(items: queuedItems, isKeyboardActive: isKeyboardActive)
                    Divider()
                        .overlay(palette.border.opacity(0.45))
                }

                let textLineLimit = HCComposerLayoutPolicy.composerLineLimit(
                    isKeyboardActive: isKeyboardActive,
                    hasQueuedItems: !queuedItems.isEmpty
                )
                let textMinHeight = HCComposerLayoutPolicy.composerTextMinHeight(
                    isKeyboardActive: isKeyboardActive,
                    hasQueuedItems: !queuedItems.isEmpty
                )

                VStack(alignment: .leading, spacing: 8) {
                    ComposerAttachmentPreviewStrip(
                        attachments: scene.composerAttachments,
                        onRemove: { id in
                            withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                                scene.removeComposerAttachment(id: id)
                            }
                        }
                    )

                    ComposerPastedTextStrip(
                        blocks: scene.composerPastedBlocks,
                        onRemove: { id in
                            withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                                scene.removePastedTextBlock(id: id)
                            }
                        }
                    )

                    Group {
                    #if canImport(UIKit)
                    HCComposerTextView(
                        text: $bindableScene.composerText,
                        isFocused: isComposerFocused,
                        placeholder: streaming ? "输入追问，将加入排队或插队引导…" : "发消息，/ 命令，@ 引用文件",
                        lineLimit: textLineLimit.upperBound,
                        minHeight: textMinHeight,
                        textColor: palette.textPrimary,
                        placeholderColor: palette.textSecondary,
                        returnKeySends: scene.environment.preferences.appearance.returnKeySendsMessage,
                        completionActive: autocompleteTrigger != nil,
                        onReturn: {
                            if applyCompletion() { return true }
                            guard scene.environment.preferences.appearance.returnKeySendsMessage else { return false }
                            if canSend && !scene.isSending {
                                triggerSendDraft()
                            }
                            return true
                        },
                        onMoveCompletion: { _ = moveCompletion($0) },
                        onLargePaste: { text in
                            withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) { scene.addPastedTextBlock(text) }
                        },
                        onImagePaste: { pasteComposerImages() }
                    )
                    .onChange(of: scene.composerText) { _, _ in autocompleteSelection = 0 }
                    #else
                    TextField(
                        streaming ? "输入追问，将加入排队或插队引导…" : "发消息，/ 命令，@ 引用文件",
                        text: $bindableScene.composerText,
                        axis: .vertical
                    )
                    .focused($textFieldFocused).accessibilityIdentifier("chat-composer-input")
                    .composerImagePasteMonitor(isActive: textFieldFocused) { pasteComposerImages() }
                    .onChange(of: textFieldFocused) { _, value in isComposerFocused.wrappedValue = value }
                    .onChange(of: isComposerFocused.wrappedValue) { _, value in textFieldFocused = value }
                    .lineLimit(textLineLimit)
                    .frame(minHeight: textMinHeight, alignment: .topLeading)
                    .font(.body)
                    .foregroundStyle(palette.textPrimary)
                    .submitLabel(scene.environment.preferences.appearance.returnKeySendsMessage ? .send : .return)
                    .onKeyPress(.downArrow) { moveCompletion(1) }
                    .onKeyPress(.upArrow) { moveCompletion(-1) }
                    .onChange(of: scene.composerText) { _, _ in autocompleteSelection = 0 }
                    .onSubmit {
                        if applyCompletion() { return }
                        guard scene.environment.preferences.appearance.returnKeySendsMessage, canSend && !scene.isSending else { return }
                        triggerSendDraft()
                    }
                    #if os(macOS)
                    .onKeyPress(.return, phases: .down) { press in
                        if press.modifiers.contains(.command) {
                            if canSend && !scene.isSending {
                                triggerSendDraft(mode: press.modifiers.contains(.shift) ? .steer : nil)
                            }
                            return .handled
                        }
                        if applyCompletion() { return .handled }
                        let hasMarkedText = (NSApp.keyWindow?.firstResponder as? NSTextInputClient)?.hasMarkedText() == true
                        let action = HCComposerReturnPolicy.macReturnAction(
                            returnKeySendsMessage: scene.environment.preferences.appearance.returnKeySendsMessage,
                            shiftPressed: press.modifiers.contains(.shift),
                            optionPressed: press.modifiers.contains(.option),
                            hasMarkedText: hasMarkedText,
                            canSend: canSend,
                            isSending: scene.isSending
                        )
                        switch action {
                        case .ignore:
                            return .ignored
                        case .insertNewline:
                            if let textView = NSApp.keyWindow?.firstResponder as? NSTextView {
                                textView.insertNewlineIgnoringFieldEditor(nil)
                            } else {
                                scene.composerText.append("\n")
                            }
                            return .handled
                        case .send:
                            triggerSendDraft()
                            return .handled
                        }
                    }
                    #endif
                    #endif
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, hasAttachments ? 4 : (queuedItems.isEmpty ? 12 : 9))

                    HStack(spacing: 8) {
                        // Claude / ChatGPT minimalist `+` attachment & workspace files menu on the leading edge
                        Menu {
                            if scene.selectedWorkspace != nil {
                                Button {
                                    HCHaptics.light()
                                    isComposerFocused.wrappedValue = false
                                    scene.showWorkspaceFilesSheet = true
                                } label: {
                                    Label("浏览工作区文件与目录", systemImage: "folder")
                                }
                            }

                            Button {
                                showFileImporter = true
                            } label: {
                                Label("上传文件到工作区并引用", systemImage: "doc.badge.plus")
                            }

                            Divider()

                            Button {
                                showPhotoPicker = true
                            } label: {
                                Label("从相册选择图片", systemImage: "photo.on.rectangle.angled")
                            }
                            .disabled(scene.composerAttachments.count >= 10)

                            #if os(iOS)
                            if CameraImagePickerSheet.isCameraAvailable {
                                Button {
                                    showCameraPicker = true
                                } label: {
                                    Label("拍照添加图片", systemImage: "camera")
                                }
                                .disabled(scene.composerAttachments.count >= 10)
                            }

                            if pasteboardHasImages {
                                Button {
                                    if !pasteComposerImages() { store.showToast("剪贴板中没有可用图片") }
                                } label: {
                                    Label("粘贴剪贴板图片", systemImage: "doc.on.clipboard")
                                }
                                .disabled(scene.composerAttachments.count >= 10)
                            }
                            #endif

                            #if os(macOS)
                            Button {
                                if !pasteComposerImages() { store.showToast("剪贴板中没有可用图片") }
                            } label: {
                                Label("粘贴剪贴板截图/图片", systemImage: "doc.on.clipboard")
                            }
                            .disabled(scene.composerAttachments.count >= 10)
                            #endif
                        } label: {
                            Group {
                                if store.isUploadingFile {
                                    ProgressView()
                                        .controlSize(.small)
                                } else {
                                    Image(systemName: "plus")
                                        .font(.system(size: 16, weight: .medium))
                                        .foregroundStyle(palette.textSecondary)
                                }
                            }
                            .frame(width: 32, height: 32)
                            .contentShape(Circle())
                            .background(
                                Circle()
                                    .fill(palette.isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.045))
                            )
                        }
                        .hcGlassMorphID("composer-plus", in: composerActionNS)
                        .accessibilityLabel("添加文件、图片或浏览工作目录")
                        .task { await trackPasteboardImages() }

                        // Quiet Claude/ChatGPT borderless model selector
                        Button {
                            HCHaptics.light()
                            isComposerFocused.wrappedValue = false
                            showModelPicker = true
                        } label: {
                            HStack(spacing: 4) {
                                Text(activeModelLabel)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(palette.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                Image(systemName: "chevron.down")
                                    .hcScaledFont(size: 9, weight: .semibold)
                                    .foregroundStyle(palette.textMuted)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .layoutPriority(1)
                        .accessibilityLabel("选择模型：\(activeModelLabel)")

                        if let selection = scene.activeModelSelection, !selection.effortSwitchTargets.isEmpty {
                            effortSelectorControl(selection: selection)
                        }

                        Spacer(minLength: 4)

                        HCGlassEffectGroup(spacing: 6) {
                            HStack(spacing: 6) {
                                // Show follow-up mode toggle only while streaming or when steer mode is active
                                if streaming || scene.composerFollowUpMode == .steer {
                                    Menu {
                                        Button {
                                            if scene.composerFollowUpMode != .queue {
                                                HCHaptics.selection()
                                            }
                                            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                                scene.composerFollowUpMode = .queue
                                            }
                                        } label: {
                                            Label(
                                                scene.composerFollowUpMode == .queue ? "排队发送（当前）" : "排队发送",
                                                systemImage: scene.composerFollowUpMode == .queue ? "checkmark" : "text.line.last.and.arrowtriangle.forward"
                                            )
                                        }

                                        Button {
                                            if scene.composerFollowUpMode != .steer {
                                                HCHaptics.selection()
                                            }
                                            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                                                scene.composerFollowUpMode = .steer
                                            }
                                        } label: {
                                            Label(
                                                scene.composerFollowUpMode == .steer ? "插队引导（当前）" : "插队引导",
                                                systemImage: scene.composerFollowUpMode == .steer ? "checkmark" : "bolt.fill"
                                            )
                                        }
                                    } label: {
                                        let isSteer = scene.composerFollowUpMode == .steer
                                        Image(systemName: isSteer ? "bolt.fill" : "text.line.last.and.arrowtriangle.forward")
                                            .font(.system(size: 12, weight: .semibold))
                                            .hcSymbolReplace()
                                            .foregroundStyle(isSteer ? palette.accent : palette.textSecondary)
                                            .frame(width: 30, height: 30)
                                            .contentShape(Circle())
                                            .background(
                                                Circle().fill(isSteer ? palette.accentSoft : Color.clear)
                                            )
                                    }
                                    .accessibilityLabel(scene.composerFollowUpMode == .steer ? "发送模式：插队引导" : "发送模式：排队发送")
                                }

                                if !canSend && !streaming || voiceDictation.state != .idle {
                                    Button {
                                        HCHaptics.medium()
                                        voiceDictation.toggle(environment: scene.environment, scene: scene, currentText: scene.composerText) { nextText in
                                            scene.composerText = nextText
                                        }
                                    } label: {
                                        Group {
                                            if voiceDictation.isTranscribing {
                                                ProgressView()
                                                    .controlSize(.small)
                                                    .tint(palette.accent)
                                            } else {
                                                Image(systemName: voiceDictation.isRecording ? "stop.fill" : "mic")
                                                    .font(.system(size: voiceDictation.isRecording ? 11 : 15, weight: .medium))
                                                    .foregroundStyle(voiceDictation.isRecording ? .white : palette.textSecondary)
                                                    .hcSymbolPulse(isActive: voiceDictation.isRecording)
                                            }
                                        }
                                        .frame(width: 32, height: 32)
                                        .contentShape(Circle())
                                        .background(
                                            Circle()
                                                .fill(voiceDictation.isRecording ? palette.danger : Color.clear)
                                        )
                                    }
                                    .buttonStyle(HCTactileButtonStyle(.icon))
                                    .contextMenu {
                                        if let degraded = HCVoiceEngineAvailability.evaluate(
                                            engine: scene.environment.voicePreferences.engine,
                                            serverConfigured: scene.accountSession?.voiceTranscriptionStatus.configured == true
                                        ).detail {
                                            Section {
                                                Label(degraded, systemImage: "exclamationmark.triangle")
                                            }
                                        }
                                        Section("切换语音识别引擎") {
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
                                        }
                                        Divider()
                                        Button {
                                            scene.openPlatformDestination(.voiceInput)
                                        } label: {
                                            Label("语音设置…", systemImage: "slider.horizontal.3")
                                        }
                                    }
                                    .hcGlassMorphID("composer-mic", in: composerActionNS)
                                    .accessibilityLabel(voiceDictation.isRecording ? "停止并转写语音" : (voiceDictation.state != .idle ? "取消语音输入" : "语音输入（长按切换引擎）"))
                                }

                                // Primary Action Buttons:
                                // Always allow sending when user has typed text or attached images, even while streaming.
                                if streaming || stopping {
                                    Button {
                                        HCHaptics.medium()
                                        Task { await scene.stopActiveSession() }
                                    } label: {
                                        Group {
                                            if stopping {
                                                ProgressView()
                                                    .controlSize(.mini)
                                                    .tint(.white)
                                            } else {
                                                Image(systemName: "stop.fill")
                                                    .hcScaledFont(size: 11, weight: .bold)
                                                    .foregroundStyle(palette.isDark ? Color.black : Color.white)
                                            }
                                        }
                                        .frame(width: 32, height: 32)
                                        .contentShape(Circle())
                                        .background(Circle().fill(stopping ? palette.warning : palette.textPrimary))
                                    }
                                    .buttonStyle(HCTactileButtonStyle(.icon))
                                    .disabled(stopping)
                                    .hcGlassMorphID("composer-stop", in: composerActionNS)
                                    .transition(.scale(scale: 0.78).combined(with: .opacity))
                                    .accessibilityLabel(stopping ? "正在停止生成" : "停止生成")
                                }

                                if !(streaming || stopping) || canSend {
                                    Button {
                                        triggerSendDraft()
                                    } label: {
                                        Group {
                                            if scene.isSending {
                                                ProgressView()
                                                    .controlSize(.small)
                                                    .tint(palette.onAccent)
                                            } else {
                                                Image(systemName: "arrow.up")
                                                    .hcScaledFont(size: 14, weight: .bold)
                                                    .foregroundStyle(canSend ? palette.onAccent : palette.textMuted)
                                                    .hcSymbolReplace()
                                            }
                                        }
                                        .frame(width: 32, height: 32)
                                        .contentShape(Circle())
                                        .background(
                                            Circle()
                                                .fill(canSend ? palette.accent : (palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)))
                                        )
                                    }
                                    .buttonStyle(HCTactileButtonStyle(.icon))
                                    .disabled(!canSend || scene.isSending)
                                    #if os(macOS)
                                    .keyboardShortcut(.return, modifiers: .command)
                                    .help("发送消息（⌘↩）")
                                    #endif
                                    .hcGlassMorphID("composer-send", in: composerActionNS)
                                    .transition(.scale(scale: 0.82).combined(with: .opacity))
                                    .accessibilityLabel(streaming ? "发送追问消息" : "发送消息").accessibilityIdentifier("chat-send-button")
                                }
                            }
                            .animation(HCMotion.resolve(HCMotion.bouncy, reduceMotion: reduceMotion), value: streaming)
                            .animation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion), value: canSend)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 11)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            // Keep container non-interactive so typing inside TextField never triggers Liquid Glass press-bounce distortion.
            .hcConcentricLiquidGlass(radius: .composer, interactive: false)
            #if os(macOS)
            .onDrop(of: [.image, .fileURL], isTargeted: nil) { providers in
                handleMacImageDrop(providers)
            }
            #endif
            .animation(HCMotion.resolve(HCMotion.bouncy, reduceMotion: reduceMotion), value: scene.composerAttachments.count)
        }
        .background { ComposerRunStateObserver(runState: $runState) }
        .sheet(isPresented: $showModelPicker) {
            ModelPickerSheet()
                .presentationDetents([.fraction(0.82), .large])
                .presentationDragIndicator(.visible)
                .presentationCornerRadius(32)
                .presentationBackground(.ultraThinMaterial)
                .hcAdaptiveSheetFrame(minWidth: 500, idealWidth: 560, minHeight: 500, idealHeight: 620)
        }
        .photosPicker(
            isPresented: $showPhotoPicker,
            selection: $selectedPhotoItems,
            maxSelectionCount: remainingImageSlots,
            matching: .images
        )
        .animation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion), value: voiceDictation.errorMessage)
        .onChange(of: scene.composerText) { oldValue, newValue in
            voiceDictation.handleComposerTextChanged(from: oldValue, to: newValue)
        }
        .onDisappear {
            voiceDictation.cancel()
        }
        .onChange(of: selectedPhotoItems) { _, items in
            guard !items.isEmpty else { return }
            let picked = items
            let generation = store.loginGeneration
            let targetSessionKey = scene.activeSessionKey
            selectedPhotoItems = []
            Task {
                for item in picked {
                    if let rawData = try? await item.loadTransferable(type: Data.self),
                       let attachment = await ChatImageCodec.makeOutgoingAttachmentOffMain(from: rawData) {
                        scene.addComposerAttachment(attachment, to: targetSessionKey, generation: generation)
                    }
                }
            }
        }
        #if os(iOS)
        .fullScreenCover(isPresented: $showCameraPicker) {
            let generation = store.loginGeneration
            let targetSessionKey = scene.activeSessionKey
            CameraImagePickerSheet { rawData in
                Task {
                    if let attachment = await ChatImageCodec.makeOutgoingAttachmentOffMain(from: rawData, fileName: "camera.jpg") {
                        scene.addComposerAttachment(attachment, to: targetSessionKey, generation: generation)
                    }
                }
            }
            .ignoresSafeArea()
        }
        #endif
        .fileImporter(
            isPresented: $showFileImporter,
            allowedContentTypes: [.item],
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case let .success(urls):
                guard let url = urls.first else { return }
                let scope = store.taskScope
                let targetSessionKey = scene.activeSessionKey
                store.taskScope.spawn {
                    guard scope.isActive, scene.activeSessionKey == targetSessionKey else { return }
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer {
                        if accessed { url.stopAccessingSecurityScopedResource() }
                    }
                    do {
                        let data = try await OffMainWork.run(priority: .userInitiated) { try Data(contentsOf: url) }
                        let mimeType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                        await scene.uploadFileToActiveWorkspace(
                            fileName: url.lastPathComponent,
                            data: data,
                            mimeType: mimeType,
                            insertReference: true,
                            sessionKey: targetSessionKey
                        )
                    } catch {
                        store.chatError = "读取文件失败：\(error.localizedDescription)"
                    }
                }
            case let .failure(error):
                let message = error.localizedDescription
                let scope = store.taskScope
                store.taskScope.spawn {
                    guard scope.isActive else { return }
                    store.chatError = "选择文件失败：\(message)"
                }
            }
        }
    }
}

struct ComposerRunState: Equatable {
    var running = false
    var stopping = false
}

/// Zero-size leaf: reads the reducer-derived run flags and writes them up only when they change.
private struct ComposerRunStateObserver: View {
    @Environment(SceneSession.self) private var scene
    @Binding var runState: ComposerRunState

    var body: some View {
        let current = ComposerRunState(running: scene.isActiveSessionRunning, stopping: scene.isActiveSessionStopping)
        Color.clear
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
            .onChange(of: current, initial: true) { _, value in
                if runState != value { runState = value }
            }
    }
}
