import PhotosUI
import HappyClawChatUI
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
import HappyClawFeatureSupport
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif


extension GlassChatComposer {
    @ViewBuilder
    func effortSelectorControl(selection: SessionModelSelectionState) -> some View {
        let targets = selection.effortSwitchTargets
        let currentEffort = targets.first(where: \.isCurrent)?.effort
            ?? selection.effectiveEffort
            ?? targets.first?.effort
            ?? "medium"

        if targets.count > 1 {
            Menu {
                Section("推理思考强度") {
                    ForEach(targets) { target in
                        Button {
                            HCHaptics.selection()
                            Task {
                                await scene.applyEffortTarget(target, in: selection)
                            }
                        } label: {
                            if target.isCurrent {
                                Label(ModelEffortLabels.display(for: target.effort), systemImage: "checkmark")
                            } else {
                                Text(ModelEffortLabels.display(for: target.effort))
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Text(ModelEffortLabels.display(for: currentEffort))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(palette.isDark ? palette.textPrimary.opacity(0.84) : palette.textSecondary)
                        .fixedSize(horizontal: true, vertical: false)
                    Image(systemName: "chevron.down")
                        .hcScaledFont(size: 9, weight: .semibold)
                        .foregroundStyle(palette.isDark ? palette.textSecondary : palette.textMuted)
                }
                .padding(.horizontal, 6)
                .frame(minHeight: HCComposerHitTarget.minimum)
                .contentShape(Rectangle())
            }
            .menuIndicator(.hidden)
            .buttonStyle(.borderless)
            .accessibilityLabel("切换思考强度：\(ModelEffortLabels.display(for: currentEffort))")
        } else {
            Text("· \(ModelEffortLabels.display(for: currentEffort))")
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.textMuted)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.vertical, 6)
            .accessibilityLabel("当前模型固定思考强度：\(ModelEffortLabels.display(for: currentEffort))")
        }
    }

    // MARK: - Stop ↔ Send Anti-Mistap Guard (`HCStopSendGuard`)

    /// Combines zero-frame local `HCStopSendGuard` stopping state (with 10 s liveness patience)
    /// with the store's stopping state for the active session.
    func effectiveStoppingState(streaming: Bool, storeStopping: Bool) -> Bool {
        scene.stopSendGuard.effectiveStopping(
            isGenerating: streaming,
            storeStopping: storeStopping,
            sessionKey: scene.activeSessionKey
        )
    }

    /// Handles a Stop tap (or Esc stop): pins the exact `(workspaceJid, sessionId, accountSessionID)`
    /// synchronously at tap time, enters `stopping` immediately on frame 0, suppresses duplicates
    /// for up to 10 s `stopPatience`, permits a deduplication-clearing retry after 10 s, and rolls
    /// back local stopping immediately if the request explicitly fails.
    @discardableResult
    func handleStopAction(streaming: Bool, storeStopping: Bool) -> Bool {
        guard let wsJid = scene.selectedWorkspaceJid,
              let sid = scene.selectedSessionId else {
            return false
        }
        let originSessionKey = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: sid)
        let originAccountID = scene.accountSession?.id
        guard let request = scene.stopSendGuard.beginStop(
            isGenerating: streaming,
            sessionKey: originSessionKey
        ) else {
            return false
        }
        HCHaptics.medium()
        let scene = scene
        Task { @MainActor in
            let delivered = await scene.stopSession(
                workspaceJid: wsJid,
                sessionId: sid,
                expectedAccountSessionID: originAccountID,
                forceRetryAfterPatience: request.isPatienceRetry
            )
            if !delivered,
               scene.accountSession?.id == originAccountID,
               scene.store.isSessionRunning(workspaceJid: wsJid, sessionId: sid) {
                scene.stopSendGuard.cancelStop(
                    token: request.token,
                    sessionKey: originSessionKey
                )
            }
        }
        return true
    }

    /// Handles a touch/pointer tap on the Send button, swallowing inertial mistaps during the
    /// post-generation coyote-time guard (350 ms natural end / 450 ms after stop). Hardware Return
    /// and keyboard shortcuts call `triggerSendDraft()` directly and are never blocked.
    func handleTouchSendTap(streaming: Bool, mode: FollowUpMode? = nil) {
        guard !scene.stopSendGuard.isTouchSendGuarded(
            isGenerating: streaming,
            sessionKey: scene.activeSessionKey
        ) else {
            return
        }
        triggerSendDraft(mode: mode)
    }

    /// `+`: attachments and workspace files. Shared by the capsule and the card.
    @ViewBuilder
    func plusMenu(well plusHasWell: Bool = false) -> some View {
        // Claude / ChatGPT minimalist `+` attachment & workspace files menu on the leading edge
        let intelligence = HCOnDeviceIntelligenceService.shared
        let hasDraftText = !scene.composerDraftBoundaries.isEmpty
        let showsInlinePolish = intelligence.canOfferInlineAssist && (hasDraftText || intelligence.isPolishingDraft)
        #if canImport(UIKit)
        HCComposerLazyAttachMenuButton(
            accessibilityLabel: "添加文件、图片或浏览工作目录",
            items: {
                buildLazyPlusMenuItems(
                    intelligence: intelligence,
                    showsInlinePolish: showsInlinePolish
                )
            }
        ) {
            plusMenuIcon(isBusy: store.isUploadingFile || intelligence.isPolishingDraft)
        }
        .frame(minWidth: HCComposerHitTarget.minimum, minHeight: HCComposerHitTarget.minimum)
        #else
        Menu {
            if showsInlinePolish {
                if intelligence.isPolishingDraft {
                    Button(role: .destructive) {
                        HCHaptics.light()
                        intelligence.cancelInlinePolish()
                    } label: {
                        Label("取消端侧润色", systemImage: "xmark.circle")
                    }
                } else {
                    Button {
                        triggerOnDeviceDraftPolish()
                    } label: {
                        Label("端侧润色", systemImage: "sparkles")
                    }
                }
                Divider()
            }

            if scene.selectedWorkspace != nil {
                Button {
                    HCHaptics.light()
                    isComposerFocused.wrappedValue = false
                    scene.showWorkspaceFilesSheet = true
                } label: {
                    Label("浏览工作区文件", systemImage: "folder")
                }
            }

            Button {
                isComposerModalPresented.wrappedValue = true
                showFileImporter = true
            } label: {
                Label("上传文件", systemImage: "doc.badge.plus")
            }

            Divider()

            Button {
                isComposerModalPresented.wrappedValue = true
                showPhotoPicker = true
            } label: {
                Label("从相册选择", systemImage: "photo.on.rectangle.angled")
            }
            .disabled(scene.composerAttachments.count >= 10)

            Divider()
            voiceEngineMenu

            Button {
                if !pasteComposerImages() { store.showToast("剪贴板中没有可用图片") }
            } label: {
                Label("粘贴图片", systemImage: "doc.on.clipboard")
            }
            .disabled(scene.composerAttachments.count >= 10)
        } label: {
            plusMenuIcon(isBusy: store.isUploadingFile || intelligence.isPolishingDraft)
        }
        .menuIndicator(.hidden)
        .hcNativeGlassButtonStyle(prominent: false, shape: .circle)
        .frame(minWidth: HCComposerHitTarget.minimum, minHeight: HCComposerHitTarget.minimum)
        .accessibilityLabel("添加文件、图片或浏览工作目录")
        #endif
    }

    private func plusMenuIcon(isBusy: Bool) -> some View {
        Group {
            if isBusy {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: "plus")
                    .hcScaledFont(size: 18, weight: .medium)
                    .foregroundStyle(palette.textPrimary)
            }
        }
        .frame(width: 22, height: 22)
    }

    #if canImport(UIKit)
    private func buildLazyPlusMenuItems(
        intelligence: HCOnDeviceIntelligenceService,
        showsInlinePolish: Bool
    ) -> [HCComposerLazyMenuItem] {
        var items: [HCComposerLazyMenuItem] = []
        if showsInlinePolish {
            if intelligence.isPolishingDraft {
                items.append(HCComposerLazyMenuItem(
                    title: "取消端侧润色",
                    systemImage: "xmark.circle",
                    destructive: true,
                    action: {
                        HCHaptics.light()
                        intelligence.cancelInlinePolish()
                    }
                ))
            } else {
                items.append(HCComposerLazyMenuItem(
                    title: "端侧润色",
                    systemImage: "sparkles",
                    action: { triggerOnDeviceDraftPolish() }
                ))
            }
        }

        let startsFilesGroup = !items.isEmpty
        if scene.selectedWorkspace != nil {
            items.append(HCComposerLazyMenuItem(
                title: "浏览工作区文件",
                systemImage: "folder",
                startsGroup: startsFilesGroup,
                action: {
                    HCHaptics.light()
                    isComposerFocused.wrappedValue = false
                    scene.showWorkspaceFilesSheet = true
                }
            ))
        }
        items.append(HCComposerLazyMenuItem(
            title: "上传文件",
            systemImage: "doc.badge.plus",
            startsGroup: startsFilesGroup && scene.selectedWorkspace == nil,
            action: {
                isComposerModalPresented.wrappedValue = true
                showFileImporter = true
            }
        ))

        let attachmentLimitReached = scene.composerAttachments.count >= 10
        items.append(HCComposerLazyMenuItem(
            title: "从相册选择",
            systemImage: "photo.on.rectangle.angled",
            disabled: attachmentLimitReached,
            startsGroup: true,
            action: {
                isComposerModalPresented.wrappedValue = true
                showPhotoPicker = true
            }
        ))
        if CameraImagePickerSheet.isCameraAvailable {
            items.append(HCComposerLazyMenuItem(
                title: "拍照添加图片",
                systemImage: "camera",
                disabled: attachmentLimitReached,
                action: {
                    isComposerModalPresented.wrappedValue = true
                    showCameraPicker = true
                }
            ))
        }
        // Lazy pasteboard check: evaluated strictly inside `UIDeferredMenuElement.uncached`
        // when the user opens `+`, eliminating session-switch XPC stalls and system paste banners.
        if HCClipboard.hasImages {
            items.append(HCComposerLazyMenuItem(
                title: "粘贴图片",
                systemImage: "doc.on.clipboard",
                disabled: attachmentLimitReached,
                action: {
                    if !pasteComposerImages() { store.showToast("剪贴板中没有可用图片") }
                }
            ))
        }

        items.append(Self.makeVoiceEngineLazyMenuItem(scene: scene, onShowToast: { store.showToast($0) }))
        return items
    }

    static func makeVoiceEngineLazyMenuItem(
        scene: SceneSession,
        onShowToast: @escaping (String) -> Void
    ) -> HCComposerLazyMenuItem {
        var children: [HCComposerLazyMenuItem] = []
        if let degraded = HCVoiceEngineAvailability.evaluate(
            engine: scene.environment.voicePreferences.engine,
            serverConfigured: scene.accountSession?.voiceTranscriptionStatus.configured == true
        ).detail {
            children.append(HCComposerLazyMenuItem(
                title: degraded,
                systemImage: "exclamationmark.triangle",
                disabled: true
            ))
        }
        let currentEngine = scene.environment.voicePreferences.engine
        for (idx, engine) in HCVoiceEngine.allCases.enumerated() {
            children.append(HCComposerLazyMenuItem(
                title: engine.displayName,
                systemImage: currentEngine == engine ? "checkmark" : engine.systemImage,
                startsGroup: idx == 0 && !children.isEmpty,
                checked: currentEngine == engine,
                action: {
                    HCHaptics.selection()
                    scene.environment.voicePreferences.engine = engine
                    onShowToast("已切换语音引擎：\(engine.displayName)")
                }
            ))
        }
        children.append(HCComposerLazyMenuItem(
            title: "语音设置…",
            systemImage: "slider.horizontal.3",
            startsGroup: true,
            action: {
                scene.openPlatformDestination(.voiceInput)
            }
        ))
        return HCComposerLazyMenuItem(
            title: "语音识别引擎",
            systemImage: "waveform",
            startsGroup: true,
            children: children
        )
    }
    #endif

    func triggerOnDeviceDraftPolish() {
        let intelligence = HCOnDeviceIntelligenceService.shared
        guard intelligence.canOfferInlineAssist, !intelligence.isPolishingDraft else { return }
        let originalDraft = scene.composerText
        guard originalDraft.contains(where: { !$0.isWhitespace }) else { return }
        let originSessionKey = scene.activeSessionKey
        let originLoginGeneration = store.loginGeneration
        HCHaptics.light()
        Task { @MainActor in
            do {
                let result = try await intelligence.runInlineDraftPolish(originalDraft)
                guard !Task.isCancelled,
                      store.loginGeneration == originLoginGeneration,
                      scene.activeSessionKey == originSessionKey else {
                    return
                }
                guard scene.composerText == originalDraft else {
                    store.showToast("草稿已修改，已保留当前输入")
                    return
                }
                scene.composerText = result.polishedText
                HCHaptics.success()
                let summary = result.summaryOfChanges.trimmingCharacters(in: .whitespacesAndNewlines)
                store.showToast(summary.isEmpty ? "已完成端侧润色" : "端侧润色：\(summary)")
            } catch is CancellationError {
                return
            } catch let error as HCOnDeviceIntelligenceError where error == .busy {
                return
            } catch {
                store.showToast(error.localizedDescription)
            }
        }
    }

    /// Attaches pasteboard images (#188). Returns false when the pasteboard holds no image.
    @discardableResult
    func pasteComposerImages() -> Bool {
        var handled = false
        withAnimation(HCMotion.resolve(HCMotion.bouncy, reduceMotion: reduceMotion)) {
            handled = scene.pasteComposerImagesFromPasteboard()
        }
        return handled
    }

    #if os(macOS)
    func handleMacImageDrop(_ providers: [NSItemProvider]) -> Bool {
        var accepted = false
        // Pin the drop target: encoding is async (RFC-0003 P0-6), the session may change meanwhile.
        let targetSessionKey = scene.activeSessionKey
        let generation = store.loginGeneration
        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                accepted = true
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    guard let data = item as? Data,
                          let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                    let fileData = try? Data(contentsOf: url)
                    let fileName = url.lastPathComponent
                    Task { @MainActor in
                        guard let fileData,
                              let attachment = await ChatImageCodec.makeOutgoingAttachmentOffMain(from: fileData, fileName: fileName) else { return }
                        scene.addComposerAttachment(attachment, to: targetSessionKey, generation: generation)
                        store.showToast("已添加拖入图片 \(fileName)")
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                accepted = true
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { @Sendable data, _ in
                    guard let data else { return }
                    Task { @MainActor in
                        guard let attachment = await ChatImageCodec.makeOutgoingAttachmentOffMain(from: data, fileName: "dropped.png") else { return }
                        scene.addComposerAttachment(attachment, to: targetSessionKey, generation: generation)
                        store.showToast("已添加拖入图片")
                    }
                }
            }
        }
        return accepted
    }
    #endif

    @ViewBuilder
    func composerInputLeaf(
        streaming: Bool,
        stopping: Bool,
        canSend: Bool,
        isCapsule: Bool,
        offersPageEditor: Bool,
        textLineLimit: ClosedRange<Int>,
        textMinHeight: CGFloat,
        canNavigateAutocomplete: Bool,
        showsAutocompleteOverlay: Bool,
        escapeCommandActive: Bool
    ) -> some View {
        #if canImport(UIKit)
        ComposerTextInputLeaf(
            isComposerFocused: isComposerFocused,
            composerCaretSelection: $composerCaretSelection,
            autocompleteSelection: $autocompleteSelection,
            dismissedAutocompleteKey: $dismissedAutocompleteKey,
            showPageEditor: $showPageEditor,
            streaming: streaming,
            stopping: stopping,
            canSend: canSend,
            isCapsule: isCapsule,
            offersPageEditor: offersPageEditor,
            textLineLimit: textLineLimit,
            textMinHeight: textMinHeight,
            canNavigateAutocomplete: canNavigateAutocomplete,
            showsAutocompleteOverlay: showsAutocompleteOverlay,
            escapeCommandActive: escapeCommandActive,
            selectionResetGeneration: composerSelectionResetGeneration,
            compositionCommitter: compositionCommitter,
            isSoftwareKeyboardVisible: isSoftwareKeyboardVisible,
            onReturn: { isHandlingPaste, anySoftwareKeyboardVisible in
                if applyCompletion() { return true }
                guard HCWindowCommandPolicy.shouldReturnKeySendOnUIKit(
                    hardwareKeyboardAttached: HCComposerFocusPolicy.hardwareKeyboardAttached,
                    isSoftwareKeyboardVisible: anySoftwareKeyboardVisible,
                    isHandlingPaste: isHandlingPaste,
                    returnKeySendsMessage: scene.environment.preferences.appearance.returnKeySendsMessage
                ) else { return false }
                if canSend && !scene.isSending {
                    triggerSendDraft()
                }
                return true
            },
            onMoveCompletion: { moveCompletion($0) },
            onDismissCompletion: { dismissCompletion() },
            onImagePaste: { pasteComposerImages() },
            onKeyboardShortcut: { key, hasMarked in
                handleKeyboardShortcut(key, hasMarkedText: hasMarked, canSend: canSend, streaming: streaming, stopping: stopping)
            },
            onTriggerSendDraft: { triggerSendDraft() },
            onApplyCompletion: { applyCompletion() }
        )
        #else
        ComposerTextInputLeaf(
            isComposerFocused: isComposerFocused,
            composerCaretSelection: $composerCaretSelection,
            autocompleteSelection: $autocompleteSelection,
            dismissedAutocompleteKey: $dismissedAutocompleteKey,
            showPageEditor: $showPageEditor,
            streaming: streaming,
            stopping: stopping,
            canSend: canSend,
            isCapsule: isCapsule,
            offersPageEditor: offersPageEditor,
            textLineLimit: textLineLimit,
            textMinHeight: textMinHeight,
            canNavigateAutocomplete: canNavigateAutocomplete,
            showsAutocompleteOverlay: showsAutocompleteOverlay,
            escapeCommandActive: escapeCommandActive,
            selectionResetGeneration: composerSelectionResetGeneration,
            textFieldFocused: $textFieldFocused,
            onSyncMacCaretSelection: { text, textView in syncMacCaretSelection(for: text, expectedTextView: textView) },
            hasMacMarkedText: { hasMacMarkedText },
            onReturn: { _, _ in
                if applyCompletion() { return true }
                guard HCComposerLayoutPolicy.touchReturnKeySends else { return false }
                if canSend && !scene.isSending {
                    triggerSendDraft()
                }
                return true
            },
            onMoveCompletion: { moveCompletion($0) },
            onDismissCompletion: { dismissCompletion() },
            onImagePaste: { pasteComposerImages() },
            onKeyboardShortcut: { key, hasMarked in
                handleKeyboardShortcut(key, hasMarkedText: hasMarked, canSend: canSend, streaming: streaming, stopping: stopping)
            },
            onTriggerSendDraft: { triggerSendDraft() },
            onApplyCompletion: { applyCompletion() }
        )
        #endif
    }
}
