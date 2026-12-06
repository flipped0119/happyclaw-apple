import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawFeatures

#if os(macOS)
import AppKit

/// Native macOS (Tahoe 26+) multi-window + MenuBarExtra client shell sharing the
/// exact 4-layer SwiftPM core (`HappyClawKit` / `HappyClawCore` / `HappyClawDesignSystem` / `HappyClawFeatures`).
@main
struct HappyClawMacApp: App {
    @State private var store: AppStore

    init() {
        let shared = AppStore()
        _store = State(initialValue: shared)
        HappyClawIntentRouter.store = shared
        HappyClawShortcuts.updateAppShortcutParameters()
    }

    var body: some Scene {
        WindowGroup("HappyClaw", id: "main") {
            HappyClawSceneView(sharedStore: store)
                .frame(minWidth: 860, minHeight: 580)
        }
        .defaultSize(width: 1180, height: 780)
        .commands { HappyClawWindowCommands() }

        MenuBarExtra {
            MacMenuBarContent(store: store)
        } label: {
            Label(
                "HappyClaw",
                systemImage: store.activeReducer.isStreaming ? "sparkles" : "bubble.left.and.text.bubble.right"
            )
        }
        .menuBarExtraStyle(.menu)
    }
}

private struct MacMenuBarContent: View {
    let sharedStore: AppStore
    init(store: AppStore) { self.sharedStore = store }
    private var store: AppStore { focusedStore ?? sharedStore }
    @Environment(\.openWindow) private var openWindow

    @FocusedValue(\.happyClawWindowStore) private var focusedStore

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
