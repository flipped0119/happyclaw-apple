import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDiagnostics
import HappyClawFeatures
import HappyClawKit
import HappyClawFeatureSupport

#if os(macOS)
import AppKit

/// macOS AppDelegate wiring APNs remote notification token callbacks into `APNsPushCenter.shared`
/// when `HAPPYCLAW_MAC_APNS=YES` is enabled for signed macOS TestFlight builds (RFC-0002 §4.3).
final class HappyClawMacAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            APNsPushCenter.shared.configureNotificationCenterDelegate()
        }
    }

    func application(
        _ application: NSApplication,
        didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
    ) {
        Task { @MainActor in
            APNsPushCenter.shared.handleRegisteredDeviceToken(deviceToken)
        }
    }

    func application(
        _ application: NSApplication,
        didFailToRegisterForRemoteNotificationsWithError error: any Error
    ) {
        Task { @MainActor in
            APNsPushCenter.shared.handleRegistrationError(error)
        }
    }
}

/// Native macOS (Tahoe 26+) multi-window + MenuBarExtra client shell sharing the
/// SwiftPM layers (`HappyClawKit` / `HappyClawCore` / `HappyClawSession` / `HappyClawDesignSystem` / `HappyClawFeatures`).
@main
struct HappyClawMacApp: App {
    @NSApplicationDelegateAdaptor(HappyClawMacAppDelegate.self) private var appDelegate
    @State private var environment: AppEnvironment

    init() {
        HCCrashDiagnosticsCenter.shared.install()
        HCDiagnosticsLog.installSharedKitSink()
        let appEnv = AppEnvironment()
        _environment = State(initialValue: appEnv)
        HappyClawShortcuts.updateAppShortcutParameters()
    }

    var body: some Scene {
        WindowGroup("HappyClaw", id: "main") {
            HappyClawSceneView(environment: environment)
                .frame(minWidth: 920, minHeight: 620)
        }
        .defaultSize(width: 1240, height: 820)
        // Standard title bar: the system draws the session title and subtitle next to the
        // sidebar, and the traffic lights and sidebar toggle sit in the toolbar, so no view
        // has to reserve clearance for them.
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands {
            // View ▸ Show/Hide Sidebar (⌃⌘S) and the toolbar customisation items, as in every Mac app.
            SidebarCommands()
            HappyClawWindowCommands()
        }

        MenuBarExtra {
            MacMenuBarContent(environment: environment)
        } label: {
            Label(
                "HappyClaw",
                systemImage: (!AppLockCoordinator.shared.isLocked && !environment.activeStore.runningSessions.isEmpty) ? "sparkles" : "bubble.left.and.text.bubble.right"
            )
        }
        .menuBarExtraStyle(.menu)

        Settings {
            HappyClawAuxiliarySceneView(environment: environment) {
                HappyClawMacSettingsView(environment: environment)
            }
        }
    }
}

/// Native macOS Settings window (⌘,) exposing Appearance, Voice ASR, and Account preferences.
/// Protected by `.hcAppLockGate()` so opening ⌘, while locked can never bypass App Lock.
private struct HappyClawMacSettingsView: View {
    let environment: AppEnvironment

    var body: some View {
        let store = environment.activeStore
        HappyClawThemeContainer(preferences: environment.preferences.appearance) {
            HappyClawSettingsTabsView()
                .environment(environment)
                .environment(store)
                .frame(width: 640, height: 540)
                .hcAppLockGate()
        }
    }
}

private struct MacMenuBarContent: View {
    let environment: AppEnvironment
    private var store: AppStore { focusedScene?.store ?? environment.activeStore }
    private var appLock: AppLockCoordinator { AppLockCoordinator.shared }
    @Environment(\.openWindow) private var openWindow

    @FocusedValue(\.happyClawSceneSession) private var focusedScene

    private var runningSessions: [(key: String, workspace: WorkspaceGroup, session: SessionInfo)] {
        store.runningSessions.map {
            (key: SessionAddress.runtimeJid(workspaceJid: $0.workspace.jid, sessionId: $0.session.id), workspace: $0.workspace, session: $0.session)
        }
    }

    var body: some View {
        Group {
            if appLock.isLocked {
                Text("HappyClaw · 已锁定")
                Divider()
                Button("打开主窗口") {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "main")
                }
                Divider()
                Button("退出 HappyClaw") {
                    NSApp.terminate(nil)
                }
                .keyboardShortcut("q", modifiers: .command)
            } else {
                Text(store.wsConnected ? "HappyClaw · 在线" : "HappyClaw · 连接中")
                if !runningSessions.isEmpty {
                    Text("正在执行：\(runningSessions.count) 个会话")
                    Menu("中断运行中的会话") {
                        ForEach(runningSessions, id: \.key) { item in
                            let stopping = store.isSessionStopping(workspaceJid: item.workspace.jid, sessionId: item.session.id)
                            Button(stopping ? "正在停止：\(item.workspace.name) / \(item.session.name)" : "中断：\(item.workspace.name) / \(item.session.name)") {
                                Task { _ = await store.interruptSession(workspaceJid: item.workspace.jid, sessionId: item.session.id) }
                            }
                            .disabled(stopping)
                        }
                    }
                }
                if let ws = focusedScene?.selectedWorkspace ?? store.selectedWorkspace,
                   let sess = focusedScene?.selectedSession ?? store.selectedSession {
                    Text("当前：\(ws.name) / \(sess.name)")
                }

                Divider()

                Button("打开主窗口") {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "main")
                }

                Button("在当前工作区新建对话") {
                    NSApp.activate(ignoringOtherApps: true)
                    openWindow(id: "main")
                    if let wsJid = focusedScene?.selectedWorkspaceJid ?? store.selectedWorkspaceJid ?? store.workspaces.first?.jid {
                        Task {
                            if let created = await store.createSession(in: wsJid) {
                                if let focusedScene {
                                    await focusedScene.selectSession(workspaceJid: wsJid, sessionId: created.id, switchToChat: true, loadContent: false)
                                } else {
                                    store.openChatDetail()
                                }
                            }
                        }
                    }
                }
                .disabled(store.workspaces.isEmpty)

                if !store.workspaces.isEmpty {
                    Menu("快速切换工作区") {
                        ForEach(store.workspaces.prefix(8)) { ws in
                            Button(ws.name) {
                                NSApp.activate(ignoringOtherApps: true)
                                openWindow(id: "main")
                                if let first = store.sessionsByWorkspace[ws.jid]?.first {
                                    Task {
                                        _ = await environment.routeSystemAction(
                                            .session(workspace: ws.jid, id: first.id),
                                            send: false
                                        )
                                    }
                                } else if let focusedScene {
                                    focusedScene.selectedWorkspaceJid = ws.jid
                                    focusedScene.selectedSessionId = nil
                                    focusedScene.selectedTab = .chat
                                } else {
                                    store.selectedWorkspaceJid = ws.jid
                                    store.selectedTab = .chat
                                }
                            }
                        }
                    }
                }

                Divider()

                Button("刷新连接与状态") {
                    Task { await store.refreshWorkspaces() }
                }

                Button("退出 HappyClaw") {
                    NSApp.terminate(nil)
                }
                .keyboardShortcut("q", modifiers: .command)
            }
        }
    }
}
#endif
