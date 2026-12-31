import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawFeatureSupport

extension FocusedValues {
    @Entry public var happyClawWindowStore: AppStore?
}

/// Pure hardware-keyboard command gating rules.
enum HCWindowCommandPolicy: Equatable, Sendable {
    static func == (lhs: Self, rhs: Self) -> Bool { switch lhs {} }

    /// Send shortcuts (`⌘↩`, `⌘⇧↩`) only fire when the active primary section is Chat and no
    /// blocking modal or pushed detail route (Settings Sheet, Command Palette, Quick Switcher,
    /// Inbox, pushed Work Item detail, dialogs) is presented.
    static func canSendDraft(
        selectedTab: AppTab,
        modal: HCEscapeStopPolicy.ModalState
    ) -> Bool {
        HCShellChromePolicy.section(for: selectedTab) == .chat && !modal.anyPresented
    }
}

public struct HappyClawWindowCommands: Commands {
    @FocusedValue(\.happyClawSceneSession) private var scene
    @FocusedValue(\.happyClawWindowStore) private var store
    @Environment(\.openWindow) private var openWindow
    public init() {}
    public var body: some Commands {
        CommandGroup(replacing: .newItem) {
            #if canImport(AppKit) && !targetEnvironment(macCatalyst)
            Button("新建窗口") { openWindow(id: "main") }.keyboardShortcut("n", modifiers: [.command, .option])
            #endif
            guardedButton("新建会话") { newSession() }.keyboardShortcut("n", modifiers: .command)
                .disabled(AppLockCoordinator.shared.isLocked || store?.workspaces.isEmpty != false)
            guardedButton("新建工作区") {
                scene?.selectedTab = .chat
                scene?.showCreateWorkspace = true
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(AppLockCoordinator.shared.isLocked || scene == nil)
        }
        CommandMenu("会话") {
            Group {
                guardedButton("快速切换工作区与会话…") { scene?.requestOpenQuickSwitcher() }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
                asyncButton("刷新工作区与会话") { await store?.refreshWorkspaces() }
                    .keyboardShortcut("r", modifiers: .command)
                guardedButton("显示或隐藏会话详情") { scene?.inspectorPresented.toggle() }
                    .keyboardShortcut("i", modifiers: [.command, .option])
                asyncButton(currentSessionPinned ? "取消置顶当前会话" : "置顶当前会话") { await togglePinCurrentSession() }
                    .keyboardShortcut("p", modifiers: [.command, .option])
                    .disabled(scene?.selectedSession == nil)
                #if canImport(AppKit) && !targetEnvironment(macCatalyst)
                guardedButton("工作区文件与 Git 变更") { scene?.openWorkspaceFiles() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                    .disabled(scene?.canOpenWorkspaceFilesFromCommand != true)
                #endif
                Divider()
                guardedButton("命令面板") {
                    scene?.commandPaletteSearchOnly = false
                    scene?.commandPalettePresented = true
                }
                .keyboardShortcut("k", modifiers: .command)
                guardedButton("搜索会话") {
                    scene?.commandPaletteSearchOnly = true
                    scene?.commandPalettePresented = true
                }
                .keyboardShortcut("f", modifiers: .command)
                asyncButton("停止生成") { await scene?.stopActiveSession() }
                    .keyboardShortcut(".", modifiers: .command)
                    .disabled(scene?.isActiveSessionRunning != true || scene?.isActiveSessionStopping == true)
                // Esc stops too, but only while no sheet/palette/dialog owns the Esc key (#189).
                asyncButton("停止生成（Esc）") { await scene?.stopActiveSession() }
                    .keyboardShortcut(.escape, modifiers: [])
                    .disabled(!escapeStopsRun)
                asyncButton("上一个会话") { await cycleSession(-1) }
                    .keyboardShortcut("[", modifiers: .command)
                asyncButton("下一个会话") { await cycleSession(1) }
                    .keyboardShortcut("]", modifiers: .command)
                asyncButton("发送消息") {
                    guard canSendDraft else { return }
                    _ = await scene?.sendCurrentDraft()
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(!canSendDraft)
                asyncButton("引导当前运行") {
                    guard canSendDraft else { return }
                    _ = await scene?.sendCurrentDraft(mode: .steer)
                }
                .keyboardShortcut(.return, modifiers: [.command, .shift])
                .disabled(!canSendDraft)
                Divider()
                guardedButton("对话与工作区") { scene?.selectedTab = .chat }.keyboardShortcut("1", modifiers: .command)
                guardedButton("智能体") { scene?.selectedTab = .agents }.keyboardShortcut("2", modifiers: .command)
                guardedButton("自动化") { scene?.selectedTab = .automations }.keyboardShortcut("3", modifiers: .command)
                guardedButton(AppTab.platform.title) { scene?.selectedTab = .platform }.keyboardShortcut("4", modifiers: .command)
            }
            .disabled(AppLockCoordinator.shared.isLocked || scene == nil)
        }
    }

    private func guardedButton(_ title: String, action: @escaping @MainActor () -> Void) -> some View {
        Button(title) {
            WindowCommandActionDispatcher.runSync(store: store ?? scene?.store, action: action)
        }
    }

    private func asyncButton(_ title: String, action: @escaping @MainActor () async -> Void) -> some View {
        Button(title) {
            WindowCommandActionDispatcher.runAsync(store: store ?? scene?.store, action: action)
        }
    }

    private var canSendDraft: Bool {
        guard let scene else { return false }
        return HCWindowCommandPolicy.canSendDraft(
            selectedTab: scene.selectedTab,
            modal: scene.escapeModalState
        )
    }

    private var escapeStopsRun: Bool {
        guard let scene else { return false }
        return HCEscapeStopPolicy.shouldStop(
            isRunning: scene.isActiveSessionRunning,
            isStopping: scene.isActiveSessionStopping,
            modal: scene.escapeModalState
        )
    }

    /// ⌘[ / ⌘]: previous / next session of the current workspace, in sidebar order (#189).
    private func cycleSession(_ offset: Int) async {
        guard let scene, let store, let jid = scene.selectedWorkspaceJid,
              let ids = store.sessionsByWorkspace[jid]?.map(\.id),
              let next = HCSessionCycle.adjacent(in: ids, current: scene.selectedSessionId, offset: offset) else { return }
        await scene.selectSession(workspaceJid: jid, sessionId: next, switchToChat: true)
    }

    private var currentSessionPinned: Bool { scene?.selectedSession?.isPinned == true }

    private func togglePinCurrentSession() async {
        guard let scene, let store, let jid = scene.selectedWorkspaceJid, let session = scene.selectedSession else { return }
        await store.togglePinSession(workspaceJid: jid, session: session)
    }

    private func newSession() {
        guard let scene, let store, let jid = scene.selectedWorkspaceJid ?? store.workspaces.first?.jid else { return }
        scene.selectedTab = .chat
        scene.newSessionWorkspaceJid = jid
    }
}

struct CommandPaletteView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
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
        if !scene.commandPaletteSearchOnly {
            result += [
                Entry(id: "new", title: "新建会话", subtitle: "⌘N", defersUntilDismiss: true) {
                    if let jid = scene.selectedWorkspaceJid ?? store.workspaces.first?.jid {
                        scene.selectedTab = .chat
                        scene.newSessionWorkspaceJid = jid
                    }
                },
                Entry(id: "workspace", title: "新建工作区", subtitle: "⌘⇧N", defersUntilDismiss: true) {
                    scene.selectedTab = .chat
                    scene.showCreateWorkspace = true
                },
                Entry(id: "pending", title: "查看待处理", subtitle: "收件箱", defersUntilDismiss: true) { scene.openInbox() },
                Entry(id: "stop", title: "停止生成", subtitle: "⌘.") { Task { await scene.stopActiveSession() } }
            ]
        }
        for ws in store.workspaces {
            if !scene.commandPaletteSearchOnly {
                result.append(Entry(id: "ws:" + ws.jid, title: ws.name, subtitle: "工作区") {
                    scene.selectedTab = .chat
                    if let first = store.sessionsByWorkspace[ws.jid]?.first {
                        let scope = store.taskScope
                        store.taskScope.spawn {
                            guard scope.isActive else { return }
                            await scene.selectSession(workspaceJid: ws.jid, sessionId: first.id, switchToChat: true)
                        }
                    } else {
                        scene.selectedWorkspaceJid = ws.jid
                        scene.selectedSessionId = nil
                        scene.clearSelectedSessionComposerState()
                    }
                })
            }
            for session in store.sessionsByWorkspace[ws.jid] ?? [] {
                result.append(Entry(id: ws.jid + "#" + session.id, title: session.name, subtitle: ws.name) {
                    Task { await scene.selectSession(workspaceJid: ws.jid, sessionId: session.id, switchToChat: true) }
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
                                .frame(minHeight: HCPointerMetrics.listRowMinHeight).contentShape(Rectangle())
                        }.buttonStyle(.plain)
                            .listRowBackground(index == selected ? Color.accentColor.opacity(0.14) : Color.clear)
                    }.onChange(of: selected) { _, index in
                        if entries.indices.contains(index) { proxy.scrollTo(entries[index].id) }
                    }
                }
                if entries.isEmpty { ContentUnavailableView.search(text: query) }
            }
            .navigationTitle(scene.commandPaletteSearchOnly ? "搜索会话" : "命令面板")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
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

enum HCSessionCycle {
    /// Next id `offset` steps from `current`, wrapping around; the first (or last) when `current`
    /// is missing; nil when there is nowhere else to go.
    static func adjacent(in ids: [String], current: String?, offset: Int) -> String? {
        guard !ids.isEmpty, offset != 0 else { return nil }
        guard let current, let index = ids.firstIndex(of: current) else {
            return offset > 0 ? ids.first : ids.last
        }
        guard ids.count > 1 else { return nil }
        let count = ids.count
        return ids[((index + offset) % count + count) % count]
    }
}
