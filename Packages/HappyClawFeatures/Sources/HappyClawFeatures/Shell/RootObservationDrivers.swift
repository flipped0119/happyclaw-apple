import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawFeatureSupport

/// Zero-size driver isolating global sheets, alerts, confirmation dialogs, and web-route handoffs
/// from `RootContentContainer.body` so modal/overlay toggles never redraw the root shell.
/// Split into two shallow leaf drivers so unoptimized Debug builds keep small stack frames.
struct RootModalPresentationDriver: View {
    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .background { RootSheetPresentationDriver() }
            .background { RootRouteAndAlertDriver() }
    }
}

private struct RootSheetPresentationDriver: View {
    @Environment(SceneSession.self) private var scene
    @State private var pendingPaletteAction: (@MainActor () -> Void)? = nil

    var body: some View {
        @Bindable var bindableScene = scene
        let appLock = AppLockCoordinator.shared

        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .confirmationDialog("清空当前会话上下文？", isPresented: Binding(
                get: { scene.contextResetTarget != nil },
                set: { if !$0 { scene.contextResetTarget = nil } }
            ), titleVisibility: .visible) {
                Button("删除当前会话消息并清空上下文", role: .destructive) {
                    let target = scene.contextResetTarget
                    scene.contextResetTarget = nil
                    if let target { Task { await scene.clearActiveHistory(sessionKey: target) } }
                }
                Button("取消", role: .cancel) { scene.contextResetTarget = nil }
            } message: {
                Text("会删除当前会话消息并清空模型上下文。工作区文件和持久记忆会保留。")
            }
            .sheet(
                isPresented: $bindableScene.commandPalettePresented,
                onDismiss: {
                    let action = pendingPaletteAction
                    pendingPaletteAction = nil
                    guard !appLock.isLocked else { return }
                    action?()
                }
            ) {
                CommandPaletteView { deferred in
                    pendingPaletteAction = deferred
                }
            }
            .sheet(isPresented: Binding(
                get: { scene.newSessionWorkspaceJid != nil },
                set: { if !$0 { scene.newSessionWorkspaceJid = nil } }
            )) {
                if let jid = scene.newSessionWorkspaceJid {
                    SessionCreationSheet(workspaceJid: jid).id(jid)
                }
            }
            .sheet(item: Binding(
                get: { scene.presentedWorkItemDetailID.map(HCWorkItemSheetTarget.init) },
                set: { if $0 == nil { scene.presentedWorkItemDetailID = nil } }
            )) { target in
                WorkItemDetailSheetByID(workItemID: target.id) {
                    scene.presentedWorkItemDetailID = nil
                }
            }
    }
}

private struct RootRouteAndAlertDriver: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene

    var body: some View {
        @Bindable var bindableScene = scene

        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .openWebRoute(on: Binding(
                get: { scene.showCreateWorkspace ? true : nil },
                set: { scene.showCreateWorkspace = $0 ?? false }
            )) { _ in .newWorkspace }
            .openWebRoute(on: $bindableScene.profileBindingWorkspaceJid) { jid in
                store.workspaces.first { $0.jid == jid }.map { HCWebRoute.workspaceSettings(folder: $0.folder) } ?? .home
            }
            .openWebRoute(on: $bindableScene.imBindingTarget) { _ in .imBindings }
            .alert(
                store.pendingPairConfirmation?.title ?? "确认配对？",
                isPresented: Binding(
                    get: { store.pendingPairConfirmation != nil },
                    set: { if !$0 { store.pendingPairConfirmation = nil } }
                ),
                presenting: store.pendingPairConfirmation
            ) { confirmation in
                if confirmation.canConnect {
                    Button(confirmation.confirmTitle, role: confirmation.isDestructive ? .destructive : nil) {
                        HCHaptics.medium()
                        Task { await store.redeemPairingLink(confirmation.link) }
                    }
                }
                Button("取消", role: .cancel) {
                    store.pendingPairConfirmation = nil
                }
            } message: { confirmation in
                Text(confirmation.message)
            }
    }
}

/// Zero-size driver isolating App Lock transient overlay dismissal, toast anchoring,
/// and connection-state system-route consumption from `RootContentContainer.body`.
struct RootSystemEffectsDriver: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    #if !canImport(UIKit)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #endif

    private var appLock: AppLockCoordinator { AppLockCoordinator.shared }

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onChange(of: appLock.isLocked, initial: true) { _, locked in
                if locked {
                    scene.dismissTransientOverlaysForAppLock()
                    store.dismissTransientOverlaysForAppLock()
                }
            }
            .task(id: store.connectionState) {
                await store.consumePendingSystemRoute()
                await scene.seedSelectionIfNeeded(respectPendingSystemRoute: true)
            }
            #if canImport(UIKit)
            // RFC-0003 P1-5: the toast lives in its own pass-through window above sheets.
            .background(HCToastWindowAnchor(toast: store.platformToast, palette: palette) { store.platformToast = nil })
            #endif
    }
}

#if !canImport(UIKit)
/// Isolated macOS top toast overlay so toast changes never invalidate `RootContentContainer.body`.
struct RootMacToastOverlay: View {
    @Environment(AppStore.self) private var store
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Group {
            if let toast = store.platformToast {
                HCToastCapsule(
                    message: toast,
                    style: toast.contains("失败") || toast.contains("错误") ? .error : .success,
                    onDismiss: { store.platformToast = nil }
                )
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(HCMotion.resolve(HCMotion.bouncy, reduceMotion: reduceMotion), value: store.platformToast)
    }
}
#endif
