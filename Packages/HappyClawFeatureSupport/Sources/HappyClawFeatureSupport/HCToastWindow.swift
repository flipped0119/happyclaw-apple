#if canImport(UIKit)
import SwiftUI
import UIKit
import HappyClawDesignSystem
import HappyClawDesignTokens

/// RFC-0003 P1-5：Toast 放在自己的点击穿透窗口里，显示在 sheet、全屏页之上，
/// 但在应用锁护盾（`.alert + 1`）之下；动画只在这个窗口内，不再污染根视图的事务。
@MainActor
public final class HCToastWindowController {
    private final class PassthroughWindow: UIWindow {
        weak var model: HCToastWindowModel?
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            // SwiftUI (iOS 18+) returns the hosting view for every hit, so decide by the capsule's
            // reported frame: only the toast takes touches; everything else falls through to the app.
            guard let frame = model?.toastFrame, frame.contains(point) else { return nil }
            return super.hitTest(point, with: event)
        }
    }

    private let model = HCToastWindowModel()
    private var window: UIWindow?
    private var hideTask: Task<Void, Never>?
    private weak var scene: UIWindowScene?

    public init() {}

    public func apply(toast: String?, hostWindow: UIWindow?, palette: HappyClawPalette, onDismiss: @escaping @MainActor () -> Void) {
        let scene = hostWindow?.windowScene
        if scene !== self.scene {
            tearDown()
            self.scene = scene
        }
        guard let scene else { return }
        model.palette = palette
        model.onDismiss = onDismiss
        model.toast = toast

        if window == nil, toast != nil {
            let host = UIHostingController(rootView: HCToastWindowRootView(model: model))
            host.view.backgroundColor = .clear
            let window = PassthroughWindow(windowScene: scene)
            window.model = model
            window.windowLevel = .alert
            window.backgroundColor = .clear
            window.rootViewController = host
            window.accessibilityIdentifier = "app-toast-window"
            window.isHidden = false
            self.window = window
        }
        hideTask?.cancel()
        if toast != nil {
            window?.isHidden = false
        } else if let window {
            model.toastFrame = nil
            // Hide after the exit transition so an idle full-screen window never sits above the app.
            hideTask = Task { [weak window, model] in
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled, model.toast == nil else { return }
                window?.isHidden = true
            }
        }
        window?.overrideUserInterfaceStyle = hostWindow?.overrideUserInterfaceStyle ?? .unspecified
    }

    public func tearDown() {
        hideTask?.cancel()
        window?.isHidden = true
        window = nil
    }
}

@MainActor
@Observable
final class HCToastWindowModel {
    var toast: String?
    var palette: HappyClawPalette?
    /// Capsule frame in window coordinates; nil when no toast is on screen.
    @ObservationIgnored var toastFrame: CGRect?
    @ObservationIgnored var onDismiss: @MainActor () -> Void = {}
}

private struct HCToastWindowRootView: View {
    let model: HCToastWindowModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var dragY: CGFloat = 0

    var body: some View {
        if let palette = model.palette {
            content.environment(\.hcPalette, palette)
        }
    }

    private var content: some View {
        VStack {
            if let toast = model.toast {
                HCToastCapsule(
                    message: toast,
                    style: toast.contains("失败") || toast.contains("错误") ? .error : .success,
                    onDismiss: { model.onDismiss() }
                )
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { model.toastFrame = $0 }
                .offset(y: min(0, dragY))
                .onDisappear { model.toastFrame = nil }
                .gesture(
                    DragGesture(minimumDistance: 8)
                        .updating($dragY) { value, state, _ in state = value.translation.height }
                        .onEnded { value in
                            if value.predictedEndTranslation.height < -30 { model.onDismiss() }
                        }
                )
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                .id(toast)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .animation(HCMotion.resolve(HCMotion.bouncy, reduceMotion: reduceMotion), value: model.toast)
        .onChange(of: model.toast) { _, toast in
            guard let toast else { return }
            AccessibilityNotification.Announcement(toast).post()
        }
    }
}

/// Zero-size view in the app window that finds its scene and drives the toast window.
public struct HCToastWindowAnchor: UIViewRepresentable {
    public let toast: String?
    public let palette: HappyClawPalette
    public let onDismiss: @MainActor () -> Void

    public init(toast: String?, palette: HappyClawPalette, onDismiss: @escaping @MainActor () -> Void) {
        self.toast = toast
        self.palette = palette
        self.onDismiss = onDismiss
    }

    public final class AnchorView: UIView {
        var onWindowChange: (() -> Void)?
        public override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?()
        }
    }

    public func makeCoordinator() -> HCToastWindowController { HCToastWindowController() }

    public func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        return view
    }

    public func updateUIView(_ view: AnchorView, context: Context) {
        let controller = context.coordinator
        let toast = toast, palette = palette, onDismiss = onDismiss
        view.onWindowChange = { [weak view] in
            controller.apply(toast: toast, hostWindow: view?.window, palette: palette, onDismiss: onDismiss)
        }
        controller.apply(toast: toast, hostWindow: view.window, palette: palette, onDismiss: onDismiss)
    }

    public static func dismantleUIView(_ view: AnchorView, coordinator: HCToastWindowController) {
        view.onWindowChange = nil
        coordinator.tearDown()
    }
}
#endif
