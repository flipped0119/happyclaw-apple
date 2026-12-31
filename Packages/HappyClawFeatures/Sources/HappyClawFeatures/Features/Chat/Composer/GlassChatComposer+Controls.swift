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
                // Borderless, so model and effort read as one quiet label ("Opus 5.5 · 高"), as in persona.
                HStack(spacing: 3) {
                    Text("· \(ModelEffortLabels.display(for: currentEffort))")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: true, vertical: false)
                    Image(systemName: "chevron.down")
                        .hcScaledFont(size: 9, weight: .semibold)
                        .foregroundStyle(palette.textMuted)
                }
                .frame(minHeight: HCComposerHitTarget.minimum)
                .contentShape(Rectangle())
            }
            .hcQuietMenu()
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

    /// `+`: attachments and workspace files. Shared by the capsule and the card.
    func plusMenu(well plusHasWell: Bool = false) -> some View {
        // Claude / ChatGPT minimalist `+` attachment & workspace files menu on the leading edge
        let intelligence = HCOnDeviceIntelligenceService.shared
        let hasDraftText = !scene.composerDraftBoundaries.isEmpty
        let showsInlinePolish = intelligence.canOfferInlineAssist && (hasDraftText || intelligence.isPolishingDraft)
        return Menu {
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

            #if os(iOS)
            if CameraImagePickerSheet.isCameraAvailable {
                Button {
                    isComposerModalPresented.wrappedValue = true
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
                    Label("粘贴图片", systemImage: "doc.on.clipboard")
                }
                .disabled(scene.composerAttachments.count >= 10)
            }
            #endif

            Divider()
            voiceEngineMenu

            #if os(macOS)
            Button {
                if !pasteComposerImages() { store.showToast("剪贴板中没有可用图片") }
            } label: {
                Label("粘贴图片", systemImage: "doc.on.clipboard")
            }
            .disabled(scene.composerAttachments.count >= 10)
            #endif
        } label: {
            Group {
                if store.isUploadingFile || intelligence.isPolishingDraft {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "plus")
                        .hcScaledFont(size: 23, weight: .regular)
                        .foregroundStyle(palette.textPrimary.opacity(0.78))
                }
            }
            // persona: a filled well only at rest (the capsule); the open card's + is a bare icon.
            .frame(width: HCComposerMetrics.well, height: HCComposerMetrics.well)
            .background(
                Circle()
                    .fill(palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.05))
                    .opacity(plusHasWell ? 1 : 0)
            )
            .frame(width: HCComposerHitTarget.minimum, height: HCComposerHitTarget.minimum)
            .contentShape(Circle())
        }
        .hcQuietMenu()
        .accessibilityLabel("添加文件、图片或浏览工作目录")
    }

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
            onReturn: {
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
            onReturn: {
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
