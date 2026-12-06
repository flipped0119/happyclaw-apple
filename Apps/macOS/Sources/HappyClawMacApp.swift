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
    @State private var store = AppStore()

    init() {
        HCCrashDiagnosticsCenter.shared.install()
    }

    var body: some Scene {
        WindowGroup("HappyClaw", id: "main") {
            HappyClawRootView(store: store)
                .frame(minWidth: 920, minHeight: 620)
        }
        .defaultSize(width: 1240, height: 820)
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("新建会话") {
                    guard !AppLockCoordinator.shared.isLocked else { return }
                    if let wsJid = store.selectedWorkspaceJid ?? store.workspaces.first?.jid {
                        Task { _ = await store.createSession(in: wsJid) }
                    }
                }
                .keyboardShortcut("n", modifiers: .command)
                .disabled(AppLockCoordinator.shared.isLocked || (store.selectedWorkspaceJid == nil && store.workspaces.isEmpty))

                Button("快速切换工作区与会话…") {
                    store.requestOpenQuickSwitcher()
                }
                .keyboardShortcut("k", modifiers: .command)
                .disabled(AppLockCoordinator.shared.isLocked || store.workspaces.isEmpty)

                Button("刷新工作区与会话") {
                    guard !AppLockCoordinator.shared.isLocked else { return }
                    Task { await store.refreshWorkspaces() }
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(AppLockCoordinator.shared.isLocked)
            }

            CommandMenu("会话") {
                Button("停止生成") {
                    guard !AppLockCoordinator.shared.isLocked else { return }
                    Task { await store.stopActiveSession() }
                }
                .keyboardShortcut(".", modifiers: .command)
                .disabled(AppLockCoordinator.shared.isLocked || !store.activeReducer.isStreaming)

                Button(store.inspectorPresented ? "隐藏会话检查器" : "显示会话检查器") {
                    guard !AppLockCoordinator.shared.isLocked else { return }
                    store.inspectorPresented.toggle()
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                .disabled(AppLockCoordinator.shared.isLocked)

                Divider()

                Button("对话与工作区") { store.selectedTab = .chat }
                    .keyboardShortcut("1", modifiers: .command)
                    .disabled(AppLockCoordinator.shared.isLocked)
                Button("智能体") { store.selectedTab = .agents }
                    .keyboardShortcut("2", modifiers: .command)
                    .disabled(AppLockCoordinator.shared.isLocked)
                Button("自动化") { store.selectedTab = .automations }
                    .keyboardShortcut("3", modifiers: .command)
                    .disabled(AppLockCoordinator.shared.isLocked)
                Button("平台中心") { store.selectedTab = .platform }
                    .keyboardShortcut("4", modifiers: .command)
                    .disabled(AppLockCoordinator.shared.isLocked)
            }
        }

        MenuBarExtra {
            MacMenuBarContent(store: store)
        } label: {
            Label(
                "HappyClaw",
                systemImage: store.activeReducer.isStreaming ? "sparkles" : "bubble.left.and.text.bubble.right"
            )
        }
        .menuBarExtraStyle(.menu)

        Settings {
            HappyClawMacSettingsView(store: store)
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
    let store: AppStore
    @Environment(\.openWindow) private var openWindow

    private var runningSessionCount: Int {
        store.sessionsByWorkspace.values
            .flatMap { $0 }
            .filter(\.isRunning)
            .count
    }

    var body: some View {
        Group {
            Text(store.wsConnected ? "HappyClaw · 在线" : "HappyClaw · 连接中")
            if runningSessionCount > 0 {
                Text("正在执行：\(runningSessionCount) 个会话")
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
#endif
