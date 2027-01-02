import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawFeatureSupport
import HappyClawKit
import HappyClawSession

/// Isolates `GlassChatComposer`'s five modal presentations (page editor sheet, model picker sheet,
/// photos picker, camera cover, file importer) and lifecycle observers into shallow sibling
/// `.background` leaf drivers so Debug builds stay well within the 512 KB main-thread stack budget.
struct GlassChatComposerModalsHost: View {
    let store: AppStore
    let scene: SceneSession
    let isSectionActive: Bool
    let isKeyboardActive: Bool
    let hasPresentedModal: Bool
    let remainingImageSlots: Int
    let isRunning: Bool
    let composerCaretSelection: HCComposerCaretSelection
    let isComposerFocused: Binding<Bool>
    let pendingCompactAttachAction: Binding<CompactAttachAction?>
    let isComposerModalPresented: Binding<Bool>
    @Binding var runState: ComposerRunState
    @Binding var showPageEditor: Bool
    @Binding var showModelPicker: Bool
    @Binding var showPhotoPicker: Bool
    @Binding var selectedPhotoItems: [PhotosPickerItem]
    @Binding var showFileImporter: Bool
    @Binding var showCameraPicker: Bool
    let onTrackPasteboardImages: () async -> Void
    let onTriggerSendDraft: () -> Void
    let onCaretSelectionChanged: (HCComposerCaretSelection) -> Void
    let onFocusChanged: (Bool) -> Void
    let onActiveSessionChanged: () -> Void
    let onKeyboardActiveChanged: (Bool, Bool) -> Void
    let onDeactivateOrDisappear: (_ isDisappear: Bool) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .background {
                GlassChatComposerPageEditorSheetDriver(
                    scene: scene,
                    isRunning: isRunning,
                    isComposerFocused: isComposerFocused,
                    showPageEditor: $showPageEditor,
                    onTriggerSendDraft: onTriggerSendDraft
                )
            }
            .background {
                GlassChatComposerModelPickerSheetDriver(
                    showModelPicker: $showModelPicker
                )
            }
            .background {
                GlassChatComposerPhotoAndCameraDriver(
                    store: store,
                    scene: scene,
                    remainingImageSlots: remainingImageSlots,
                    showPhotoPicker: $showPhotoPicker,
                    selectedPhotoItems: $selectedPhotoItems,
                    showCameraPicker: $showCameraPicker
                )
            }
            .background {
                GlassChatComposerFileImporterDriver(
                    store: store,
                    scene: scene,
                    showFileImporter: $showFileImporter
                )
            }
            .background {
                GlassChatComposerLifecycleDriver(
                    scene: scene,
                    isSectionActive: isSectionActive,
                    hasPresentedModal: hasPresentedModal,
                    pendingCompactAttachAction: pendingCompactAttachAction,
                    isComposerModalPresented: isComposerModalPresented,
                    runState: $runState,
                    showFileImporter: $showFileImporter,
                    showPhotoPicker: $showPhotoPicker,
                    showCameraPicker: $showCameraPicker,
                    onTrackPasteboardImages: onTrackPasteboardImages,
                    onDeactivateOrDisappear: onDeactivateOrDisappear
                )
            }
            .background {
                GlassChatComposerInputObserversDriver(
                    scene: scene,
                    isKeyboardActive: isKeyboardActive,
                    composerCaretSelection: composerCaretSelection,
                    isComposerFocused: isComposerFocused,
                    onCaretSelectionChanged: onCaretSelectionChanged,
                    onFocusChanged: onFocusChanged,
                    onActiveSessionChanged: onActiveSessionChanged,
                    onKeyboardActiveChanged: onKeyboardActiveChanged
                )
            }
    }
}

private struct GlassChatComposerPageEditorSheetDriver: View {
    let scene: SceneSession
    let isRunning: Bool
    let isComposerFocused: Binding<Bool>
    @Binding var showPageEditor: Bool
    let onTriggerSendDraft: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .sheet(isPresented: $showPageEditor, onDismiss: { isComposerFocused.wrappedValue = true }) {
                ComposerPageEditor(
                    text: Binding(
                        get: { scene.composerText },
                        set: { newValue in
                            if scene.composerText != newValue {
                                HCStreamPacer.noteTyping()
                                scene.composerText = newValue
                            }
                        }
                    ),
                    placeholder: HCComposerPlaceholder.text(
                        streaming: isRunning,
                        steer: scene.composerFollowUpMode == .steer
                    ),
                    canSend: (!scene.composerDraftBoundaries.isEmpty
                        || !scene.composerAttachments.isEmpty
                        || !scene.composerPastedBlocks.isEmpty) && !scene.isSending,
                    send: {
                        showPageEditor = false
                        onTriggerSendDraft()
                    }
                )
            }
    }
}

private struct GlassChatComposerModelPickerSheetDriver: View {
    @Binding var showModelPicker: Bool

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .sheet(isPresented: $showModelPicker) {
                ModelPickerSheet()
                    .hcMediumOrLargeSheetDetents()
                    .presentationDragIndicator(.visible)
                    .hcAdaptiveSheetFrame(minWidth: 500, idealWidth: 560, minHeight: 500, idealHeight: 620)
            }
    }
}

private struct GlassChatComposerPhotoAndCameraDriver: View {
    let store: AppStore
    let scene: SceneSession
    let remainingImageSlots: Int
    @Binding var showPhotoPicker: Bool
    @Binding var selectedPhotoItems: [PhotosPickerItem]
    @Binding var showCameraPicker: Bool

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            #if canImport(UIKit)
            .sheet(isPresented: $showPhotoPicker) {
                let generation = store.loginGeneration
                let targetSessionKey = scene.activeSessionKey
                HCPhotoLibraryPickerSheet(selectionLimit: remainingImageSlots) { rawImages in
                    guard !rawImages.isEmpty else { return }
                    Task {
                        for rawData in rawImages {
                            if let attachment = await ChatImageCodec.makeOutgoingAttachmentOffMain(from: rawData) {
                                scene.addComposerAttachment(attachment, to: targetSessionKey, generation: generation)
                            }
                        }
                    }
                }
                .ignoresSafeArea()
                .hcMediumOrLargeSheetDetents()
                .presentationDragIndicator(.visible)
            }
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
                .ignoresSafeArea(.container)
            }
            #else
            .photosPicker(
                isPresented: $showPhotoPicker,
                selection: $selectedPhotoItems,
                maxSelectionCount: remainingImageSlots,
                matching: .images
            )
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
            #endif
    }
}

#if canImport(UIKit)
/// Native `PHPickerViewController` sheet wrapper supporting `.medium`/`.large` presentation detents
/// so tapping Photo Library opens cleanly as an expandable half-sheet (FLP-533).
private struct HCPhotoLibraryPickerSheet: UIViewControllerRepresentable {
    let selectionLimit: Int
    let onPickImages: @MainActor ([Data]) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(onPickImages: onPickImages, dismiss: dismiss)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.selectionLimit = max(1, selectionLimit)
        configuration.filter = .images
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onPickImages: @MainActor ([Data]) -> Void
        let dismiss: DismissAction

        init(onPickImages: @escaping @MainActor ([Data]) -> Void, dismiss: DismissAction) {
            self.onPickImages = onPickImages
            self.dismiss = dismiss
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            let providers = results.map(\.itemProvider)
            let onPick = onPickImages
            let dismissSheet = dismiss
            Task { @MainActor in
                dismissSheet()
                guard !providers.isEmpty else { return }
                var payloads: [Data] = []
                payloads.reserveCapacity(providers.count)
                for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                    if let data = await Self.loadImageData(from: provider) {
                        payloads.append(data)
                    }
                }
                if !payloads.isEmpty {
                    onPick(payloads)
                }
            }
        }

        private static func loadImageData(from provider: NSItemProvider) async -> Data? {
            await withCheckedContinuation { continuation in
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { @Sendable data, _ in
                    continuation.resume(returning: data)
                }
            }
        }
    }
}
#endif

private struct GlassChatComposerFileImporterDriver: View {
    let store: AppStore
    let scene: SceneSession
    @Binding var showFileImporter: Bool

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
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

private struct GlassChatComposerLifecycleDriver: View {
    let scene: SceneSession
    let isSectionActive: Bool
    let hasPresentedModal: Bool
    let pendingCompactAttachAction: Binding<CompactAttachAction?>
    let isComposerModalPresented: Binding<Bool>
    @Binding var runState: ComposerRunState
    @Binding var showFileImporter: Bool
    @Binding var showPhotoPicker: Bool
    @Binding var showCameraPicker: Bool
    let onTrackPasteboardImages: () async -> Void
    let onDeactivateOrDisappear: (_ isDisappear: Bool) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .background { ComposerRunStateObserver(runState: $runState) }
            .background { ComposerStopSendGuardObserver(scene: scene) }
            .onChange(of: pendingCompactAttachAction.wrappedValue, initial: true) { _, action in
                guard let action else { return }
                isComposerModalPresented.wrappedValue = true
                pendingCompactAttachAction.wrappedValue = nil
                switch action {
                case .uploadFile:
                    showFileImporter = true
                case .photoLibrary:
                    showPhotoPicker = true
                case .camera:
                    #if canImport(UIKit)
                    showCameraPicker = true
                    #endif
                }
            }
            .onChange(of: hasPresentedModal, initial: true) { _, presented in
                if isComposerModalPresented.wrappedValue != presented {
                    isComposerModalPresented.wrappedValue = presented
                }
                if scene.composerModalPresented != presented {
                    scene.composerModalPresented = presented
                }
            }
            .onChange(of: isSectionActive) { _, active in
                if !active {
                    onDeactivateOrDisappear(false)
                }
            }
            .onDisappear {
                onDeactivateOrDisappear(true)
            }
    }
}

/// Zero-size leaf that samples `(scene.activeSessionKey, scene.isActiveSessionRunning)` together
/// from the same render snapshot so session switches never pair a newly-selected session key with
/// a stale previous-session `runState.running` value.
struct ComposerStopSendGuardObserver: View {
    struct Snapshot: Equatable {
        let sessionKey: String?
        let isRunning: Bool
    }

    let scene: SceneSession

    static func apply(
        from previous: Snapshot?,
        to current: Snapshot,
        on guardController: HCStopSendGuardController
    ) {
        if previous?.sessionKey != current.sessionKey {
            guardController.activateSession(
                current.sessionKey,
                isGenerating: current.isRunning
            )
            // When switching onto a session whose live running state already matches `isRunning`,
            // do not synthesize a fake transition from another session's prior state.
            return
        }
        guardController.handleGenerationChanged(
            isGenerating: current.isRunning,
            sessionKey: current.sessionKey
        )
    }

    var body: some View {
        let current = Snapshot(
            sessionKey: scene.activeSessionKey,
            isRunning: scene.isActiveSessionRunning
        )
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: current, initial: true) { oldValue, newValue in
                Self.apply(
                    from: oldValue == newValue ? nil : oldValue,
                    to: newValue,
                    on: scene.stopSendGuard
                )
            }
    }
}

private struct GlassChatComposerInputObserversDriver: View {
    let scene: SceneSession
    let isKeyboardActive: Bool
    let composerCaretSelection: HCComposerCaretSelection
    let isComposerFocused: Binding<Bool>
    let onCaretSelectionChanged: (HCComposerCaretSelection) -> Void
    let onFocusChanged: (Bool) -> Void
    let onActiveSessionChanged: () -> Void
    let onKeyboardActiveChanged: (Bool, Bool) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: composerCaretSelection) { _, newSelection in
                onCaretSelectionChanged(newSelection)
            }
            .onChange(of: isComposerFocused.wrappedValue) { _, focused in
                onFocusChanged(focused)
            }
            .onChange(of: scene.activeSessionKey) { _, _ in
                onActiveSessionChanged()
            }
            .onChange(of: isKeyboardActive, initial: true) { oldValue, newValue in
                onKeyboardActiveChanged(oldValue, newValue)
            }
            .onChange(of: scene.pendingComposerFocusRequest, initial: true) { _, pending in
                guard pending else { return }
                scene.pendingComposerFocusRequest = false
                isComposerFocused.wrappedValue = true
            }
    }
}

/// Concrete non-generic wrapper for the voice status bar and slash/file autocomplete overlay
/// above the composer card so `GlassChatComposer.body` stays shallow in Debug builds.
struct GlassChatComposerAuxBanners: View {
    let voiceDictation: ComposerVoiceDictation
    let showsAutocompleteOverlay: Bool
    let autocompleteTrigger: ComposerAutocompleteTrigger?
    let autocompleteOptions: [ComposerAutocompleteChoice]
    let autocompleteSelection: Int
    let isKeyboardActive: Bool
    let isCompactHeight: Bool
    let activeSessionKey: String?
    let onDismissAutocomplete: () -> Void
    let onApplyReplacement: (String, String, String?) -> Void

    var body: some View {
        VStack(spacing: isKeyboardActive ? 0 : 6) {
            ComposerVoiceStatusBar(
                voiceDictation: voiceDictation,
                micHoldHint: nil
            )

            if showsAutocompleteOverlay, let autocompleteTrigger {
                let capturedDismissKey = autocompleteTrigger.dismissKey
                let capturedSessionKey = activeSessionKey
                ComposerAutocompleteOverlay(
                    trigger: autocompleteTrigger,
                    options: autocompleteOptions,
                    selection: autocompleteSelection,
                    maxHeight: ComposerAutocompletePolicy.maxHeight(
                        isKeyboardActive: isKeyboardActive,
                        isCompactHeight: isCompactHeight
                    ),
                    onDismiss: onDismissAutocomplete
                ) { replacement, _ in
                    onApplyReplacement(replacement, capturedDismissKey, capturedSessionKey)
                }
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }
}

/// Concrete non-generic wrapper for the queued follow-ups strip inside the composer card.
struct GlassChatComposerQueuedTray: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.hcSidebarTransientState) private var shellTransientState
    let queuedItems: [QueuedFollowUp]
    let isKeyboardActive: Bool

    var body: some View {
        Group {
            if !queuedItems.isEmpty {
                QueuedFollowUpsPanel(items: queuedItems, isKeyboardActive: isKeyboardActive)
                Divider()
                    .overlay(palette.border.opacity(0.40))
            }
        }
        .onChange(of: queuedItems.isEmpty) { _, isEmpty in
            if isEmpty, shellTransientState?.queuedFollowUpsCollapsed == true {
                shellTransientState?.queuedFollowUpsCollapsed = false
            }
        }
    }
}

/// Concrete non-generic wrapper for attachment previews and pasted-text chips inside the composer
/// card so `GlassChatComposer.body` avoids nesting both strips' modifier chains directly.
struct GlassChatComposerMediaStrips: View {
    let scene: SceneSession
    let reduceMotion: Bool
    let isComposerFocused: Binding<Bool>

    var body: some View {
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
                },
                onExpandToComposer: { block in
                    withAnimation(HCMotion.resolve(HCMotion.smooth, reduceMotion: reduceMotion)) {
                        _ = scene.expandPastedTextBlockToComposer(id: block.id)
                    }
                    isComposerFocused.wrappedValue = true
                }
            )
        }
    }
}
