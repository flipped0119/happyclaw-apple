import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawFeatureSupport
import HappyClawKit

/// Detached compact glass strip floating above the 48pt capsule when follow-ups are queued
/// without inflating the idle empty composer into a two-tier card (FLP-506).
struct GlassChatComposerDetachedQueuedTray: View {
    let queuedItems: [QueuedFollowUp]
    let isKeyboardActive: Bool
    let flatSurface: Bool

    var body: some View {
        let radius = HCComposerMetrics.detachedQueuedTrayRadius
        QueuedFollowUpsPanel(items: queuedItems, isKeyboardActive: isKeyboardActive)
            .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
            .modifier(HCComposerSurface(flat: flatSurface, cornerRadius: radius))
    }
}

/// Concrete non-generic leaf for the 48pt capsule's leading `+` menu: keeps quick model &
/// reasoning-effort switching directly reachable at rest alongside file/media attachments
/// without expanding `GlassChatComposer.body`'s Debug stack frame (FLP-506).
struct GlassChatComposerCapsulePlusMenu: View {
    @Environment(\.hcPalette) private var palette
    let scene: SceneSession
    let activeModelLabel: String
    let isUploadingFile: Bool
    let pasteboardHasImages: Bool
    let isComposerFocused: Binding<Bool>
    let isComposerModalPresented: Binding<Bool>
    @Binding var showModelPicker: Bool
    @Binding var showFileImporter: Bool
    @Binding var showPhotoPicker: Bool
    @Binding var showCameraPicker: Bool
    let onPasteImages: () -> Void
    let onShowToast: (String) -> Void

    var body: some View {
        let intelligence = HCOnDeviceIntelligenceService.shared
        #if canImport(UIKit)
        HCComposerLazyAttachMenuButton(
            accessibilityLabel: "添加文件、切换模型或浏览工作目录",
            items: {
                buildLazyCapsuleMenuItems(intelligence: intelligence)
            }
        ) {
            iconLabel(isBusy: isUploadingFile || intelligence.isPolishingDraft)
        }
        .frame(minWidth: HCComposerHitTarget.minimum, minHeight: HCComposerHitTarget.minimum)
        #else
        Menu {
            if intelligence.isPolishingDraft {
                Button(role: .destructive) {
                    HCHaptics.light()
                    intelligence.cancelInlinePolish()
                } label: {
                    Label("取消端侧润色", systemImage: "xmark.circle")
                }
                Divider()
            }

            Section {
                Button {
                    HCHaptics.light()
                    isComposerModalPresented.wrappedValue = true
                    showModelPicker = true
                    isComposerFocused.wrappedValue = false
                } label: {
                    Label("切换模型：\(activeModelLabel)", systemImage: "cpu")
                }

                if let selection = scene.activeModelSelection,
                   selection.effortSwitchTargets.count > 1 {
                    let targets = selection.effortSwitchTargets
                    let currentEffort = targets.first(where: \.isCurrent)?.effort
                        ?? selection.effectiveEffort
                        ?? targets.first?.effort
                        ?? "medium"
                    Menu {
                        ForEach(targets) { target in
                            Button {
                                HCHaptics.selection()
                                Task { await scene.applyEffortTarget(target, in: selection) }
                            } label: {
                                if target.isCurrent {
                                    Label(ModelEffortLabels.display(for: target.effort), systemImage: "checkmark")
                                } else {
                                    Text(ModelEffortLabels.display(for: target.effort))
                                }
                            }
                        }
                    } label: {
                        Label("推理强度：\(ModelEffortLabels.display(for: currentEffort))", systemImage: "dial.medium")
                    }
                }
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

            Button(action: onPasteImages) {
                Label("粘贴图片", systemImage: "doc.on.clipboard")
            }
            .disabled(scene.composerAttachments.count >= 10)

            Divider()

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
                        onShowToast("已切换语音引擎：\(engine.displayName)")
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
        } label: {
            iconLabel(isBusy: isUploadingFile || intelligence.isPolishingDraft)
        }
        .menuIndicator(.hidden)
        .hcNativeGlassButtonStyle(prominent: false, shape: .circle)
        .frame(minWidth: HCComposerHitTarget.minimum, minHeight: HCComposerHitTarget.minimum)
        .accessibilityLabel("添加文件、切换模型或浏览工作目录")
        #endif
    }

    private func iconLabel(isBusy: Bool) -> some View {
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
    private func buildLazyCapsuleMenuItems(
        intelligence: HCOnDeviceIntelligenceService
    ) -> [HCComposerLazyMenuItem] {
        var items: [HCComposerLazyMenuItem] = []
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
        }

        items.append(HCComposerLazyMenuItem(
            title: "切换模型：\(activeModelLabel)",
            systemImage: "cpu",
            startsGroup: !items.isEmpty,
            action: {
                HCHaptics.light()
                isComposerModalPresented.wrappedValue = true
                showModelPicker = true
                isComposerFocused.wrappedValue = false
            }
        ))

        if let selection = scene.activeModelSelection,
           selection.effortSwitchTargets.count > 1 {
            let targets = selection.effortSwitchTargets
            let currentEffort = targets.first(where: \.isCurrent)?.effort
                ?? selection.effectiveEffort
                ?? targets.first?.effort
                ?? "medium"
            let effortChildren = targets.map { target in
                HCComposerLazyMenuItem(
                    title: ModelEffortLabels.display(for: target.effort),
                    systemImage: target.isCurrent ? "checkmark" : nil,
                    checked: target.isCurrent,
                    action: {
                        HCHaptics.selection()
                        Task { await scene.applyEffortTarget(target, in: selection) }
                    }
                )
            }
            items.append(HCComposerLazyMenuItem(
                title: "推理强度：\(ModelEffortLabels.display(for: currentEffort))",
                systemImage: "dial.medium",
                children: effortChildren
            ))
        }

        if scene.selectedWorkspace != nil {
            items.append(HCComposerLazyMenuItem(
                title: "浏览工作区文件",
                systemImage: "folder",
                startsGroup: true,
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
            startsGroup: scene.selectedWorkspace == nil,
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
        // Lazy pasteboard check: evaluated only when the user actually taps `+` to open the menu.
        if HCClipboard.hasImages {
            items.append(HCComposerLazyMenuItem(
                title: "粘贴图片",
                systemImage: "doc.on.clipboard",
                disabled: attachmentLimitReached,
                action: { onPasteImages() }
            ))
        }

        items.append(GlassChatComposer.makeVoiceEngineLazyMenuItem(scene: scene, onShowToast: { onShowToast($0) }))
        return items
    }
    #endif
}
