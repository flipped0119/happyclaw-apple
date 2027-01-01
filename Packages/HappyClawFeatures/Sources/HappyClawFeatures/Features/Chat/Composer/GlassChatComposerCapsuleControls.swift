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

            #if canImport(UIKit)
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
                Button(action: onPasteImages) {
                    Label("粘贴图片", systemImage: "doc.on.clipboard")
                }
                .disabled(scene.composerAttachments.count >= 10)
            }
            #else
            Button(action: onPasteImages) {
                Label("粘贴图片", systemImage: "doc.on.clipboard")
            }
            .disabled(scene.composerAttachments.count >= 10)
            #endif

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
            Group {
                if isUploadingFile || intelligence.isPolishingDraft {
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
        .menuIndicator(.hidden)
        .hcNativeGlassButtonStyle(prominent: false, shape: .circle)
        .frame(minWidth: HCComposerHitTarget.minimum, minHeight: HCComposerHitTarget.minimum)
        .accessibilityLabel("添加文件、切换模型或浏览工作目录")
    }
}
