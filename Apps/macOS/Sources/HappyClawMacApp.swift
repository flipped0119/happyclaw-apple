import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawFeatures
import HappyClawKit

#if os(macOS)
import AppKit

/// Native macOS (Tahoe 26+) multi-window + MenuBarExtra client shell sharing the
/// exact 4-layer SwiftPM core (`HappyClawKit` / `HappyClawCore` / `HappyClawDesignSystem` / `HappyClawFeatures`).
@main
struct HappyClawMacApp: App {
    @State private var environment: AppEnvironment

    init() {
        HCCrashDiagnosticsCenter.shared.install()
        let environment = AppEnvironment()
        // The first owner store installs itself as the current session's owner and restores it.
        _ = AppStore(environment: environment)
        _environment = State(initialValue: environment)
        HappyClawIntentRouter.environment = environment
        HappyClawShortcuts.updateAppShortcutParameters()
    }

    var body: some Scene {
        WindowGroup("HappyClaw", id: "main") {
            HappyClawSessionScene(environment: environment)
                .frame(minWidth: 920, minHeight: 620)
        }
        .defaultSize(width: 1240, height: 820)
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands { HappyClawWindowCommands() }

        MenuBarExtra {
            if let store = environment.currentSession.owner {
                MacMenuBarContent(store: store).id(environment.currentSession.id)
            }
        } label: {
            Label(
                "HappyClaw",
                systemImage: (!AppLockCoordinator.shared.isLocked && environment.currentSession.owner?.runningSessions.isEmpty == false) ? "sparkles" : "bubble.left.and.text.bubble.right"
            )
        }
        .menuBarExtraStyle(.menu)

        Settings {
            if let store = environment.currentSession.owner {
                HappyClawMacSettingsView(store: store).id(environment.currentSession.id)
            }
        }
    }
}

/// Native macOS Settings window (⌘,) exposing Appearance, Voice ASR, and Account preferences.
/// Protected by `.hcAppLockGate()` so opening ⌘, while locked can never bypass App Lock.
private struct HappyClawMacSettingsView: View {
    let store: AppStore

    var body: some View {
        HappyClawThemeContainer(preferences: store.appearance) {
            HappyClawSettingsTabsView()
                .environment(store)
                .frame(width: 640, height: 540)
                .hcAppLockGate()
        }
    }
}

private struct MacMenuBarContent: View {
    let sharedStore: AppStore
    init(store: AppStore) { self.sharedStore = store }
    private var store: AppStore { focusedStore ?? sharedStore.preferredWindowStore ?? sharedStore }
    private var appLock: AppLockCoordinator { AppLockCoordinator.shared }
    @Environment(\.openWindow) private var openWindow

    @FocusedValue(\.happyClawWindowStore) private var focusedStore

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
                if let ws = store.selectedWorkspace, let sess = store.selectedSession {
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
                    if let wsJid = store.selectedWorkspaceJid ?? store.workspaces.first?.jid {
                        Task {
                            if await store.createSession(in: wsJid) != nil {
                                store.openChatDetail()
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
                                    Task { await store.selectSession(workspaceJid: ws.jid, sessionId: first.id, switchToChat: true) }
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
