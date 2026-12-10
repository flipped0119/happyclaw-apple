import PhotosUI
import SwiftUI
import UniformTypeIdentifiers
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit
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
                    Image(systemName: "brain.head.profile")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.accent)
                    Text(ModelEffortLabels.display(for: currentEffort))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                        .fixedSize(horizontal: true, vertical: false)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(palette.accent.opacity(0.75))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
                .background(
                    Capsule()
                        .fill(palette.accent.opacity(palette.isDark ? 0.22 : 0.13))
                        .overlay(
                            Capsule().strokeBorder(palette.accent.opacity(0.32), lineWidth: 0.75)
                        )
                )
                .contentShape(Capsule())
            }
            .accessibilityLabel("切换思考强度：\(ModelEffortLabels.display(for: currentEffort))")
        } else {
            HStack(spacing: 3) {
                Image(systemName: "brain.head.profile")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                Text(ModelEffortLabels.display(for: currentEffort))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .background(
                Capsule()
                    .fill(palette.surface.opacity(0.85))
                    .overlay(
                        Capsule().strokeBorder(palette.border.opacity(0.6), lineWidth: 0.65)
                    )
            )
            .accessibilityLabel("当前模型固定思考强度：\(ModelEffortLabels.display(for: currentEffort))")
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
                              let attachment = ChatImageCodec.makeOutgoingAttachment(from: fileData, fileName: fileName) else { return }
                        scene.addComposerAttachment(attachment)
                        store.showToast("已添加拖入图片 \(fileName)")
                    }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                accepted = true
                provider.loadDataRepresentation(forTypeIdentifier: UTType.image.identifier) { data, _ in
                    guard let data else { return }
                    Task { @MainActor in
                        guard let attachment = ChatImageCodec.makeOutgoingAttachment(from: data, fileName: "dropped.png") else { return }
                        scene.addComposerAttachment(attachment)
                        store.showToast("已添加拖入图片")
                    }
                }
            }
        }
        return accepted
    }
    #endif
}

#if os(macOS)
/// SwiftUI `TextField` pastes through its AppKit field editor, so neither `onPasteCommand` nor
/// `onKeyPress` sees ⌘V. While the composer is focused a local key monitor takes ⌘V when the
/// pasteboard holds an image and leaves text pastes to the field editor (#188).
struct MacComposerImagePasteMonitor: ViewModifier {
    var isActive: Bool
    var onImagePaste: @MainActor () -> Bool
    @State private var monitor: Any?

    func body(content: Content) -> some View {
        content
            .onAppear { update(isActive) }
            .onChange(of: isActive) { _, active in update(active) }
            .onDisappear { update(false) }
    }

    private func update(_ active: Bool) {
        if active, monitor == nil {
            let handler = onImagePaste
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                guard HCComposerImagePastePolicy.isPasteShortcut(
                    characters: event.charactersIgnoringModifiers,
                    modifiers: event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                ), HCPasteboardImageReader.hasImageContent else { return event }
                return MainActor.assumeIsolated { handler() } ? nil : event
            }
        } else if !active, let token = monitor {
            NSEvent.removeMonitor(token)
            monitor = nil
        }
    }
}

extension HCComposerImagePastePolicy {
    static func isPasteShortcut(characters: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        characters?.lowercased() == "v" && modifiers.subtracting(.capsLock) == .command
    }
}
#endif
