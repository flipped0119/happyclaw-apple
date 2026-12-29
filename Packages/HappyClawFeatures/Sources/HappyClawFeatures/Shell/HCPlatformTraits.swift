import SwiftUI
import HappyClawChatUI
import HappyClawDesignSystem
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

    /// Compact-width iOS windows (iPhone portrait, iPad Slide Over / narrow split):
    /// the bottom tab bar shrinks while scrolling down (iOS 26+). Regular-width windows
    /// (unfolded Duo, iPad split/full screen) and macOS keep it unminimized.
    func hcTabBarMinimizesOnScrollDown() -> some View {
        #if canImport(AppKit)
        self
        #else
        modifier(HCTabBarMinimizeModifier())
        #endif
    }
}

#if !canImport(AppKit)
private struct HCTabBarMinimizeModifier: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.tabBarMinimizeBehavior(horizontalSizeClass == .compact ? .onScrollDown : .never)
        } else {
            content
        }
    }
}
#endif

#if canImport(AppKit)

/// SwiftUI `TextField` pastes through its AppKit field editor, so neither `onPasteCommand` nor
/// `onKeyPress` sees ⌘V. While the composer is focused a local key monitor takes ⌘V when the
/// pasteboard holds an image and leaves text pastes to the field editor (#188).
struct MacComposerImagePasteMonitor: ViewModifier {
    var isActive: Bool
    var onImagePaste: @MainActor () -> Bool
    @State private var monitor: Any?
    @State private var window = WindowBox()

    func body(content: Content) -> some View {
        content
            .background(WindowReader(box: window))
            .onAppear { update(isActive) }
            .onChange(of: isActive) { _, active in update(active) }
            .onDisappear { update(false) }
    }

    private func update(_ active: Bool) {
        if active, monitor == nil {
            let handler = onImagePaste
            let box = window
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                // App-wide monitor: only take ⌘V aimed at this composer's key window (#188).
                guard let own = box.window, event.window === own, own.isKeyWindow,
                      (own.firstResponder as? NSTextView)?.isFieldEditor == true,
                      HCComposerImagePastePolicy.isPasteShortcut(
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

final class WindowBox { weak var window: NSWindow? }

private struct WindowReader: NSViewRepresentable {
    let box: WindowBox
    func makeNSView(context: Context) -> NSView { Probe(box: box) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class Probe: NSView {
        let box: WindowBox
        init(box: WindowBox) { self.box = box; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); box.window = window }
    }
}
#endif
