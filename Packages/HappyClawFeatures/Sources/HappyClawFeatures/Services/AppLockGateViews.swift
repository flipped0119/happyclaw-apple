import Foundation
import SwiftUI
import HappyClawCore
import HappyClawDesignSystem

private struct HCAppLockOverlayContent: View {
    let coordinator: AppLockCoordinator
    let palette: HappyClawPalette

    var body: some View {
        ZStack {
            palette.canvas
                .ignoresSafeArea()
            Rectangle()
                .fill(.ultraThinMaterial)
                .ignoresSafeArea()
            VStack(spacing: 18) {
                HCBrandMark(size: 58)
                Text("HappyClaw 已锁定")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                if let err = coordinator.lastError {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(palette.danger)
                }
                Button {
                    Task { await coordinator.unlock() }
                } label: {
                    Label("使用 Face ID / Touch ID / 密码解锁", systemImage: "lock.open.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.borderedProminent)
                .tint(palette.accent)
                .disabled(coordinator.isUnlocking)
            }
            .padding(24)
        }
        .environment(\.hcPalette, palette)
        // Navigation-bar items live outside this SwiftUI subtree, so hiding `content`
        // does not reach them; marking the lock modal makes VoiceOver skip everything
        // behind it, including the session title in the bar.
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isModal)
    }
}

private struct HCPrivacyCoverContent: View {
    let palette: HappyClawPalette

    var body: some View {
        ZStack {
            palette.canvas
                .ignoresSafeArea()
            HCBrandMark(size: 58)
        }
        .environment(\.hcPalette, palette)
        .accessibilityHidden(true)
    }
}

/// Reusable lock overlay modifier applied to BOTH the main window (`HappyClawRootView`)
/// and secondary macOS scenes (`Settings` window `⌘,`) so no window bypasses App Lock.
/// Keeps `content` structurally stable across lock/unlock transitions (never swaps
/// `_ConditionalContent` branches), hides locked content from VoiceOver, and covers the window
/// with an opaque + material shield so there is neither root view-tree teardown nor idle blur cost.
public struct HCAppLockGateModifier: ViewModifier {
    @Environment(\.hcPalette) private var palette
    @Environment(\.hcScenePhase) private var scenePhase
    /// Identifies this window to the coordinator, which keeps scene state per window.
    @State private var sceneID = UUID()
    let coordinator: AppLockCoordinator

    public init(coordinator: AppLockCoordinator = .shared) {
        self.coordinator = coordinator
    }

    private static func swiftUIScenePhase(_ phase: HCScenePhase) -> ScenePhase {
        switch phase {
        case .active: return .active
        case .inactive: return .inactive
        case .background: return .background
        }
    }

    /// This window's privacy cover. On iOS the window's own phase is read directly as well, so the
    /// cover is already up in the frame where the window stops being frontmost, before the
    /// coordinator hears about it.
    private var isCovered: Bool {
        guard coordinator.isEnabled else { return false }
        #if os(iOS)
        if scenePhase != .active { return true }
        #endif
        return coordinator.isSceneObscured(sceneID)
    }

    public func body(content: Content) -> some View {
        content
            .disabled(coordinator.isLocked)
            .accessibilityHidden(coordinator.isLocked || isCovered)
            .overlay {
                if coordinator.isLocked {
                    #if os(iOS)
                    // On iOS, sheets and full-screen covers are presented by UIKit above this
                    // root view, so the interactive lock screen lives in the top-level
                    // `HCPrivacyShieldController` UIWindow (`windowLevel = .alert + 1`). Keep an
                    // opaque backdrop here for the first frame before the shield window attaches,
                    // and run the `scenePhase` auto-unlock task here.
                    HCPrivacyCoverContent(palette: palette)
                        .task(id: scenePhase) {
                            guard scenePhase == .active else { return }
                            coordinator.requestAutoUnlock()
                        }
                    #else
                    HCAppLockOverlayContent(coordinator: coordinator, palette: palette)
                        // Ask only while the scene is frontmost: the lock appears as the app enters
                        // the background, where LocalAuthentication fails at once (`notInteractive`)
                        // and would leave an error and a busy flag behind. Re-runs when the scene
                        // becomes active, but asks on its own only once per lock, so a cancelled
                        // authentication sheet does not reopen.
                        // Multi-window macOS (main + Settings ⌘,) may mount two lock overlays
                        // concurrently; the first to run consumes `autoPromptPending`, so only one
                        // sheet appears.
                        .task(id: scenePhase) {
                            guard scenePhase == .active else { return }
                            coordinator.requestAutoUnlock()
                        }
                    #endif
                } else if isCovered {
                    HCPrivacyCoverContent(palette: palette)
                }
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                coordinator.sceneDidChangePhase(sceneID, to: Self.swiftUIScenePhase(phase))
            }
            #if os(iOS)
            // Sheets and full-screen covers are presented by UIKit above this view, so a SwiftUI
            // overlay on the root view sits underneath them; a top-level window above the whole
            // scene covers and blocks interaction with all sheets while locked or obscured.
            .background {
                HCPrivacyShieldAnchor(
                    coordinator: coordinator,
                    isLocked: coordinator.isLocked,
                    isCovered: isCovered,
                    isActive: scenePhase == .active,
                    palette: palette
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            #endif
            .onDisappear {
                // A rebuilt root view disappears before its replacement reports its phase; judging
                // "no window left" right here would lock the app for a window that is still open.
                let scene = sceneID
                Task { @MainActor in coordinator.sceneDidDisconnect(scene) }
            }
    }
}

public extension View {
    func hcAppLockGate(coordinator: AppLockCoordinator = .shared) -> some View {
        modifier(HCAppLockGateModifier(coordinator: coordinator))
    }
}

#if os(iOS)
import UIKit

private struct HCPrivacyShieldRootView: View {
    let coordinator: AppLockCoordinator
    let showInteractiveLock: Bool
    let palette: HappyClawPalette

    var body: some View {
        if showInteractiveLock && coordinator.isLocked {
            HCAppLockOverlayContent(coordinator: coordinator, palette: palette)
        } else {
            HCPrivacyCoverContent(palette: palette)
        }
    }
}

/// Shows the privacy cover and interactive lock screen in a top-level window above everything the
/// app presents in this window scene — sheets, full-screen covers, and alerts included, which a
/// SwiftUI overlay on the root view sits underneath.
@MainActor
final class HCPrivacyShieldController {
    private var window: UIWindow?
    private var host: UIHostingController<HCPrivacyShieldRootView>?
    private weak var scene: UIWindowScene?
    private weak var hostWindow: UIWindow?
    /// Inputs of the last `apply`; parent re-renders with unchanged inputs are a no-op instead
    /// of rebuilding the shield's root view and re-ordering windows (RFC-0003 P1-1).
    private var lastApplied: AppliedState?

    private struct AppliedState: Equatable {
        let coordinator: ObjectIdentifier
        let isLocked: Bool
        let isCovered: Bool
        let isActive: Bool
        let hostWindow: ObjectIdentifier?
        let style: UIUserInterfaceStyle?
        let palette: HappyClawPalette
    }

    func apply(
        coordinator: AppLockCoordinator,
        isLocked: Bool,
        isCovered: Bool,
        isActive: Bool,
        hostWindow: UIWindow?,
        palette: HappyClawPalette
    ) {
        let scene = hostWindow?.windowScene
        if scene !== self.scene {
            tearDown()
            self.scene = scene
        }
        self.hostWindow = hostWindow
        guard let scene else { return }

        let applied = AppliedState(
            coordinator: ObjectIdentifier(coordinator),
            isLocked: isLocked,
            isCovered: isCovered,
            isActive: isActive,
            hostWindow: hostWindow.map(ObjectIdentifier.init),
            style: hostWindow?.overrideUserInterfaceStyle,
            palette: palette
        )
        // Same inputs: skip the rebuild, unless an interactive lock lost key status to another window.
        let lostKey = isLocked && isActive && window.map { !$0.isKeyWindow } == true
        guard applied != lastApplied || lostKey else { return }
        lastApplied = applied

        let shouldShow = isLocked || isCovered
        let showInteractiveLock = isLocked && isActive
        let rootView = HCPrivacyShieldRootView(
            coordinator: coordinator,
            showInteractiveLock: showInteractiveLock,
            palette: palette
        )

        if let host {
            host.rootView = rootView
        } else if shouldShow {
            let host = UIHostingController(rootView: rootView)
            let window = UIWindow(windowScene: scene)
            // Above sheets, full-screen covers, and alerts; system UI (Face ID, permission
            // prompts) stays on top.
            window.windowLevel = .alert + 1
            window.rootViewController = host
            window.accessibilityIdentifier = "app-privacy-shield"
            self.host = host
            self.window = window
        }

        guard let window else { return }
        window.overrideUserInterfaceStyle = hostWindow?.overrideUserInterfaceStyle ?? .unspecified
        window.isUserInteractionEnabled = isLocked
        window.accessibilityViewIsModal = showInteractiveLock

        if shouldShow {
            if showInteractiveLock {
                hostWindow?.endEditing(true)
                if window.isHidden || !window.isKeyWindow {
                    window.makeKeyAndVisible()
                }
            } else {
                window.isHidden = false
                if !isLocked && window.isKeyWindow {
                    restoreKeyWindow(in: scene, excluding: window)
                }
            }
        } else {
            let wasKey = window.isKeyWindow
            window.isHidden = true
            if wasKey {
                restoreKeyWindow(in: scene, excluding: window)
            }
        }
    }

    func tearDown() {
        let wasKey = window?.isKeyWindow == true
        let oldScene = scene
        let oldWindow = window
        window?.isUserInteractionEnabled = false
        window?.accessibilityViewIsModal = false
        window?.isHidden = true
        window = nil
        host = nil
        lastApplied = nil
        if wasKey, let oldScene {
            restoreKeyWindow(in: oldScene, excluding: oldWindow)
        }
    }

    private func restoreKeyWindow(in scene: UIWindowScene, excluding shield: UIWindow?) {
        if let hostWindow, hostWindow !== shield, !hostWindow.isHidden {
            hostWindow.makeKey()
        } else if let fallback = scene.windows.first(where: { $0 !== shield && !$0.isHidden }) {
            fallback.makeKey()
        }
    }
}

/// A zero-size view inside the gated window that finds its window scene and drives the shield.
struct HCPrivacyShieldAnchor: UIViewRepresentable {
    let coordinator: AppLockCoordinator
    let isLocked: Bool
    let isCovered: Bool
    let isActive: Bool
    let palette: HappyClawPalette

    final class AnchorView: UIView {
        var onWindowChange: (() -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?()
        }
    }

    func makeCoordinator() -> HCPrivacyShieldController { HCPrivacyShieldController() }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: AnchorView, context: Context) {
        let controller = context.coordinator
        let coordinator = coordinator
        let isLocked = isLocked
        let isCovered = isCovered
        let isActive = isActive
        let palette = palette
        // The first update can run before the view is in a window; apply again once it is.
        view.onWindowChange = { [weak view] in
            controller.apply(
                coordinator: coordinator,
                isLocked: isLocked,
                isCovered: isCovered,
                isActive: isActive,
                hostWindow: view?.window,
                palette: palette
            )
        }
        controller.apply(
            coordinator: coordinator,
            isLocked: isLocked,
            isCovered: isCovered,
            isActive: isActive,
            hostWindow: view.window,
            palette: palette
        )
    }

    static func dismantleUIView(_ view: AnchorView, coordinator: HCPrivacyShieldController) {
        view.onWindowChange = nil
        coordinator.tearDown()
    }
}
#endif
