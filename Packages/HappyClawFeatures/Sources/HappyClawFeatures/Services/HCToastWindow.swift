#if canImport(UIKit)
import SwiftUI
import UIKit
import HappyClawDesignSystem
import HappyClawDesignTokens

/// RFC-0003 P1-5：Toast 放在自己的点击穿透窗口里，显示在 sheet、全屏页之上，
/// 但在应用锁护盾（`.alert + 1`）之下；动画只在这个窗口内，不再污染根视图的事务。
@MainActor
final class HCToastWindowController {
    private final class PassthroughWindow: UIWindow {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            let hit = super.hitTest(point, with: event)
            // Only the toast itself takes touches; everything else falls through to the app.
            return hit === rootViewController?.view ? nil : hit
        }
    }

    private let model = HCToastWindowModel()
    private var window: UIWindow?
    private weak var scene: UIWindowScene?

    func apply(toast: String?, hostWindow: UIWindow?, palette: HappyClawPalette, onDismiss: @escaping @MainActor () -> Void) {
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
            window.windowLevel = .alert
            window.backgroundColor = .clear
            window.rootViewController = host
            window.accessibilityIdentifier = "app-toast-window"
            window.isHidden = false
            self.window = window
        }
        window?.overrideUserInterfaceStyle = hostWindow?.overrideUserInterfaceStyle ?? .unspecified
    }

    func tearDown() {
        window?.isHidden = true
        window = nil
    }
}

@MainActor
@Observable
final class HCToastWindowModel {
    var toast: String?
    var palette: HappyClawPalette?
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
                .offset(y: min(0, dragY))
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
struct HCToastWindowAnchor: UIViewRepresentable {
    let toast: String?
    let palette: HappyClawPalette
    let onDismiss: @MainActor () -> Void

    final class AnchorView: UIView {
        var onWindowChange: (() -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?()
        }
    }

    func makeCoordinator() -> HCToastWindowController { HCToastWindowController() }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: AnchorView, context: Context) {
        let controller = context.coordinator
        let toast = toast, palette = palette, onDismiss = onDismiss
        view.onWindowChange = { [weak view] in
            controller.apply(toast: toast, hostWindow: view?.window, palette: palette, onDismiss: onDismiss)
        }
        controller.apply(toast: toast, hostWindow: view.window, palette: palette, onDismiss: onDismiss)
    }

    static func dismantleUIView(_ view: AnchorView, coordinator: HCToastWindowController) {
        view.onWindowChange = nil
        coordinator.tearDown()
    }
}
#endif
