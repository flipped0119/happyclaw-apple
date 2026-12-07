import SwiftUI
import HappyClawCore

private struct HappyClawWindowStoreKey: FocusedValueKey { typealias Value = AppStore }
public extension FocusedValues {
    var happyClawWindowStore: AppStore? {
        get { self[HappyClawWindowStoreKey.self] }
        set { self[HappyClawWindowStoreKey.self] = newValue }
    }
}

public struct HappyClawWindowCommands: Commands {
    @FocusedValue(\.happyClawWindowStore) private var store
    @Environment(\.openWindow) private var openWindow
    public init() {}
    public var body: some Commands {
        CommandGroup(replacing: .newItem) {
            #if os(macOS)
            Button("新建窗口") { openWindow(id: "main") }.keyboardShortcut("n", modifiers: [.command, .option])
            #endif
            Button("新建会话") { newSession() }.keyboardShortcut("n", modifiers: .command)
                .disabled(AppLockCoordinator.shared.isLocked || store?.workspaces.isEmpty != false)
            Button("新建工作区") { store?.selectedTab = .chat; store?.showCreateWorkspace = true }
                .keyboardShortcut("n", modifiers: [.command, .shift]).disabled(AppLockCoordinator.shared.isLocked || store == nil)
        }
        CommandMenu("会话") {
            Group {
                Button("快速切换工作区与会话…") { store?.requestOpenQuickSwitcher() }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                Button("刷新工作区与会话") { if let store { Task { await store.refreshWorkspaces() } } }
                    .keyboardShortcut("r", modifiers: .command)
                Button("显示或隐藏会话检查器") { store?.inspectorPresented.toggle() }
                    .keyboardShortcut("i", modifiers: [.command, .option])
                Divider()
                Button("命令面板") { store?.commandPaletteSearchOnly = false; store?.commandPalettePresented = true }
                    .keyboardShortcut("k", modifiers: .command)
                Button("搜索会话") { store?.commandPaletteSearchOnly = true; store?.commandPalettePresented = true }
                    .keyboardShortcut("f", modifiers: .command)
                Button("停止生成") { if let store { Task { await store.stopActiveSession() } } }
                    .keyboardShortcut(".", modifiers: .command)
                    .disabled(store?.isActiveSessionRunning != true || store?.isActiveSessionStopping == true)
                Button("发送消息") { if let store { Task { await store.sendCurrentDraft() } } }
                    .keyboardShortcut(.return, modifiers: .command)
                Button("引导当前运行") { if let store { Task { await store.sendCurrentDraft(mode: .steer) } } }
                    .keyboardShortcut(.return, modifiers: [.command, .shift])
                Divider()
                Button("对话与工作区") { store?.selectedTab = .chat }.keyboardShortcut("1", modifiers: .command)
                Button("智能体") { store?.selectedTab = .agents }.keyboardShortcut("2", modifiers: .command)
                Button("自动化") { store?.selectedTab = .automations }.keyboardShortcut("3", modifiers: .command)
                Button("平台中心") { store?.selectedTab = .platform }.keyboardShortcut("4", modifiers: .command)
            }
            .disabled(AppLockCoordinator.shared.isLocked || store == nil)
        }
    }
    private func newSession() {
        guard let store, let jid = store.selectedWorkspaceJid ?? store.workspaces.first?.jid else { return }
        store.selectedTab = .chat; store.newSessionWorkspaceJid = jid
    }
}

struct CommandPaletteView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    var onDeferredAction: ((@escaping @MainActor () -> Void) -> Void)? = nil
    @State private var query = ""
    @State private var selected = 0
    @FocusState private var focused: Bool
    private struct Entry: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let defersUntilDismiss: Bool
        let action: @MainActor () -> Void

        init(id: String, title: String, subtitle: String, defersUntilDismiss: Bool = false, action: @escaping @MainActor () -> Void) {
            self.id = id
            self.title = title
            self.subtitle = subtitle
            self.defersUntilDismiss = defersUntilDismiss
            self.action = action
        }
    }
    private var entries: [Entry] {
        var result: [Entry] = []
        if !store.commandPaletteSearchOnly {
            result += [
                Entry(id: "new", title: "新建会话", subtitle: "⌘N", defersUntilDismiss: true) {
                    if let jid = store.selectedWorkspaceJid ?? store.workspaces.first?.jid { store.selectedTab = .chat; store.newSessionWorkspaceJid = jid }
                },
                Entry(id: "workspace", title: "新建工作区", subtitle: "⌘⇧N", defersUntilDismiss: true) { store.selectedTab = .chat; store.showCreateWorkspace = true },
                Entry(id: "pending", title: "查看待处理", subtitle: "收件箱", defersUntilDismiss: true) { store.openInbox() },
                Entry(id: "stop", title: "停止生成", subtitle: "⌘.") { Task { await store.stopActiveSession() } }
            ]
        }
        for ws in store.workspaces {
            if !store.commandPaletteSearchOnly {
                result.append(Entry(id: "ws:" + ws.jid, title: ws.name, subtitle: "工作区") {
                    store.selectedTab = .chat
                    if let first = store.sessionsByWorkspace[ws.jid]?.first {
                        let generation = store.loginGeneration
                        Task {
                            guard store.isCurrentGeneration(generation) else { return }
                            await store.selectSession(workspaceJid: ws.jid, sessionId: first.id, switchToChat: true)
                        }
                    } else {
                        store.isSwitchingSessionDraft = true
                        store.selectedWorkspaceJid = ws.jid; store.selectedSessionId = nil
                        store.composerText = ""; store.composerAttachments = []
                        store.isSwitchingSessionDraft = false
                    }
                })
            }
            for session in store.sessionsByWorkspace[ws.jid] ?? [] {
                result.append(Entry(id: ws.jid + "#" + session.id, title: session.name, subtitle: ws.name) {
                    Task { await store.selectSession(workspaceJid: ws.jid, sessionId: session.id, switchToChat: true) }
                })
            }
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.filter { q.isEmpty || ($0.title + " " + $0.subtitle).localizedCaseInsensitiveContains(q) }
    }
    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TextField("搜索工作区、会话或命令", text: $query).textFieldStyle(.roundedBorder)
                    .accessibilityLabel("搜索工作区、会话或命令").padding().focused($focused)
                    .onKeyPress(.downArrow) { selected = HCKeyboardSelection.move(selected, by: 1, count: entries.count); return .handled }
                    .onKeyPress(.upArrow) { selected = HCKeyboardSelection.move(selected, by: -1, count: entries.count); return .handled }
                    .onSubmit { activate() }
                ScrollViewReader { proxy in
                    List(Array(entries.enumerated()), id: \.element.id) { index, entry in
                        Button { perform(entry) } label: {
                            HStack { Text(entry.title); Spacer(); Text(entry.subtitle).foregroundStyle(.secondary) }
                                .frame(minHeight: 44).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                            .listRowBackground(index == selected ? Color.accentColor.opacity(0.14) : Color.clear)
                            .id(entry.id)
                    }.onChange(of: selected) { _, index in
                        if entries.indices.contains(index) { proxy.scrollTo(entries[index].id) }
                    }
                }
                if entries.isEmpty { ContentUnavailableView.search(text: query) }
            }
            .navigationTitle(store.commandPaletteSearchOnly ? "搜索会话" : "命令面板")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() }.frame(minHeight: 44) } }
        }
        .frame(minWidth: 320, idealWidth: 560, minHeight: 360, idealHeight: 500)
        .onChange(of: query) { _, _ in selected = 0 }
        .task { focused = true }
    }
    private func perform(_ entry: Entry) {
        if entry.defersUntilDismiss, let onDeferredAction {
            onDeferredAction(entry.action)
            dismiss()
        } else {
            dismiss()
            entry.action()
        }
    }
    private func activate() {
        guard entries.indices.contains(selected) else { return }
        perform(entries[selected])
    }
}
