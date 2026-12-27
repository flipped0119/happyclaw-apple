import PhotosUI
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
        Menu {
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
                showFileImporter = true
            } label: {
                Label("上传文件", systemImage: "doc.badge.plus")
            }

            Divider()

            Button {
                showPhotoPicker = true
            } label: {
                Label("从相册选择", systemImage: "photo.on.rectangle.angled")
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
                if store.isUploadingFile {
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
        .hcGlassMorphID("composer-plus", in: composerActionNS)
        .accessibilityLabel("添加文件、图片或浏览工作目录")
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
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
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
}

/// The composer's geometry, after persona's shell composer (numbers only): a 32pt-radius card,
/// 36pt round wells inside 44pt targets, and an 8pt inset row so the send circle sits concentric
/// with the corner.
enum HCComposerMetrics {
    static let radius: CGFloat = 32
    static let well: CGFloat = 38
    /// Where text, attachments and pasted blocks start inside the card.
    static let contentInset: CGFloat = 18
    /// The toolbar row's inset: puts the + glyph's left edge on `contentInset` (44pt target, ~23pt glyph).
    static let rowInset: CGFloat = 7
    static let capsuleInset: CGFloat = 4
    static let capsuleVerticalInset: CGFloat = 2
    static let capsuleFieldHeight: CGFloat = 48
}

/// Glass while floating; a flat fill and hairline while `flat`. The glass is switched to
/// `.identity` rather than removed so the text view inside keeps its identity and focus.
struct HCComposerSurface: ViewModifier {
    var flat: Bool
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: HCComposerMetrics.radius, style: .continuous)
        let solid = flat || reduceTransparency || palette.reduceGlassEffects
        let glassy = content
            .background { shape.fill(palette.elevated).opacity(solid ? 1 : 0) }
            .overlay { shape.strokeBorder(palette.border.opacity(0.8), lineWidth: 0.5).opacity(solid ? 1 : 0) }
        #if compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            glassy.glassEffect(solid ? .identity : .regular, in: shape)
        } else {
            glassy.background { shape.fill(.ultraThinMaterial).opacity(solid ? 0 : 1) }
        }
        #else
        glassy.background { shape.fill(.ultraThinMaterial).opacity(solid ? 0 : 1) }
        #endif
    }
}

/// Expands a 32pt composer control to the 44pt minimum hit target without growing its visual footprint.
enum HCComposerHitTarget {
    static let visual: CGFloat = 32
    static let minimum: CGFloat = 44
    static var outset: CGFloat { (minimum - visual) / 2 }
}
