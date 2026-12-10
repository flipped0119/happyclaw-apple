import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

/// Platform differences used by feature views, kept in Shell per ARCHITECTURE.md §5 (#110).
enum HCPlatformTraits {
    #if canImport(AppKit)
    /// Pointer-driven UI: message actions appear on hover, controls explain themselves via tooltips (#189).
    static let revealsActionsOnHover = true
    static let showsTooltips = true
    #else
    static let revealsActionsOnHover = false
    static let showsTooltips = false
    #endif
}

extension View {
    /// macOS: lets ⌘V attach pasteboard images while the composer field is focused (#188).
    /// iOS pastes through `HCComposerUITextView.paste(_:)`, so this is a no-op there.
    @ViewBuilder
    func composerImagePasteMonitor(isActive: Bool, onImagePaste: @escaping @MainActor () -> Bool) -> some View {
        #if canImport(AppKit)
        modifier(MacComposerImagePasteMonitor(isActive: isActive, onImagePaste: onImagePaste))
        #else
        self
        #endif
    }
}

#if canImport(AppKit)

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
