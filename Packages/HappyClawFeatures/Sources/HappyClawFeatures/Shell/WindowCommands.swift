import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawKit
import HappyClawDesignSystem
import HappyClawFeatureSupport

extension FocusedValues {
    @Entry public var happyClawWindowStore: AppStore?
}

/// Pure hardware-keyboard command gating rules.
enum HCWindowCommandPolicy: Equatable, Sendable {
    static func == (lhs: Self, rhs: Self) -> Bool { switch lhs {} }

    enum FindAction: Equatable, Sendable {
        case inChatSearch
        case globalSearch
    }

    /// Send shortcuts (`⌘↩`, `⌘⇧↩`) only fire when the active primary section is Chat and no
    /// blocking modal or pushed detail route (Settings Sheet, Command Palette, Quick Switcher,
    /// Inbox, pushed Work Item detail, dialogs) is presented.
    static func canSendDraft(
        selectedTab: AppTab,
        modal: HCEscapeStopPolicy.ModalState
    ) -> Bool {
        HCShellChromePolicy.section(for: selectedTab) == .chat && !modal.anyPresented
    }

    /// `⌘F` opens in-chat search when the active shell shares in-chat search state, Chat has an
    /// active session, and no non-search modal overlay is presented; otherwise it falls back to
    /// global session search (`⌘⇧F` always opens global search).
    static func resolveFindAction(
        selectedTab: AppTab,
        hasActiveSession: Bool,
        supportsInChatSearchCommand: Bool = true,
        modal: HCEscapeStopPolicy.ModalState
    ) -> FindAction {
        if supportsInChatSearchCommand,
           HCShellChromePolicy.section(for: selectedTab) == .chat,
           hasActiveSession,
           !modal.anyNonSearchModalPresented {
            return .inChatSearch
        }
        return .globalSearch
    }

    /// True whenever ANY on-screen software keyboard (docked full-width OR iPad floating keyboard,
    /// even when only partially overlapping or sitting beside a Stage Manager window) is visible
    /// inside `screenBounds`, while excluding the short hardware-keyboard shortcut bar
    /// (`height < HCKeyboardFramePolicy.shortcutBarMaxHeight`).
    static func isAnySoftwareKeyboardVisible(
        endFrame: CGRect,
        screenBounds: CGRect
    ) -> Bool {
        guard endFrame.width.isFinite, endFrame.height.isFinite,
              screenBounds.width.isFinite, screenBounds.height.isFinite,
              screenBounds.width > 0, screenBounds.height > 0,
              endFrame.height >= HCKeyboardFramePolicy.shortcutBarMaxHeight,
              endFrame.width >= 160 else {
            return false
        }
        let visibleOnScreen = screenBounds.intersection(endFrame)
        guard !visibleOnScreen.isNull else { return false }
        return visibleOnScreen.height >= HCKeyboardFramePolicy.shortcutBarMaxHeight
            && visibleOnScreen.width >= 160
    }

    /// `⌘L` focuses the chat composer unless a modal overlay is currently presented.
    static func canFocusComposer(modal: HCEscapeStopPolicy.ModalState) -> Bool {
        !modal.anyNonSearchModalPresented
    }

    /// Determines whether the focused composer should claim `Esc` via `UIKeyCommand`.
    /// Yields `Esc` whenever a non-search modal sheet/dialog is presented, while handling
    /// autocomplete dismissal, reply quote clearing, in-chat search dismissal, or run stop.
    static func isComposerEscapeCommandActive(
        showsAutocompleteOverlay: Bool,
        hasReplyQuote: Bool,
        isRunning: Bool,
        isStopping: Bool,
        modal: HCEscapeStopPolicy.ModalState
    ) -> Bool {
        guard !modal.anyNonSearchModalPresented else { return false }
        return showsAutocompleteOverlay
            || hasReplyQuote
            || modal.inChatSearch
            || (isRunning && !isStopping)
    }

    /// Resolves whether pressing Return on UIKit should send the draft directly.
    /// Pure touch software keyboards, an explicitly shown on-screen iPad keyboard, and pasted
    /// newline text always insert a literal newline; physical hardware Return sends when enabled
    /// (with Shift+Return inserting a newline).
    static func shouldReturnKeySendOnUIKit(
        hardwareKeyboardAttached: Bool,
        isSoftwareKeyboardVisible: Bool,
        isHandlingPaste: Bool = false,
        returnKeySendsMessage: Bool
    ) -> Bool {
        hardwareKeyboardAttached
            && !isSoftwareKeyboardVisible
            && !isHandlingPaste
            && returnKeySendsMessage
    }

    /// `⌘[` / `⌘]` session cycling restores composer focus on hardware-keyboard setups when Chat is active.
    static func shouldRestoreComposerFocusAfterSessionCycle(
        isMac: Bool,
        hardwareKeyboardAttached: Bool,
        modal: HCEscapeStopPolicy.ModalState
    ) -> Bool {
        (isMac || hardwareKeyboardAttached) && !modal.anyNonSearchModalPresented
    }

    /// Zero-conflict shortcut key (`⌘\`) for cross-workspace toggle back to the previous MRU session.
    static let previousSessionShortcutKey: Character = "\\"

    /// `⌘\` switches back to the most recently visited prior session across workspaces unless a
    /// non-search modal overlay is presented or no valid previous session exists in MRU history.
    static func canSwitchToPreviousSession(
        hasPreviousSession: Bool,
        modal: HCEscapeStopPolicy.ModalState
    ) -> Bool {
        hasPreviousSession && !modal.anyNonSearchModalPresented
    }
}

public struct HappyClawWindowCommands: Commands {
    @FocusedValue(\.happyClawSceneSession) private var scene
    @FocusedValue(\.happyClawWindowStore) private var store
    @Environment(\.openWindow) private var openWindow
    public init() {}
    public var body: some Commands {
        let _ = HCSessionSwitchHistoryStore.shared.ensureObserving(scene?.environment ?? AppEnvironment.active)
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
                asyncButton("切回上一会话") { await switchToPreviousSession() }
                    .keyboardShortcut(KeyEquivalent(HCWindowCommandPolicy.previousSessionShortcutKey), modifiers: .command)
                    .disabled(!canSwitchToPreviousSession)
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
                guardedButton("在当前会话中查找") {
                    performFindCommand()
                }
                .keyboardShortcut("f", modifiers: .command)
                guardedButton("全局搜索会话") {
                    scene?.commandPaletteSearchOnly = true
                    scene?.commandPalettePresented = true
                }
                .keyboardShortcut("f", modifiers: [.command, .shift])
                guardedButton("聚焦输入框") {
                    focusComposer()
                }
                .keyboardShortcut("l", modifiers: .command)
                .disabled(!canFocusComposer)
                asyncButton("停止生成") { await scene?.stopActiveSession() }
                    .keyboardShortcut(".", modifiers: .command)
                    .disabled(scene?.isActiveSessionRunning != true || scene?.isActiveSessionStopping == true)
                // Esc dismisses in-chat search first, or stops the active run only while no modal owns Esc.
                asyncButton(escapeAction == .dismissInChatSearch ? "关闭会话内查找（Esc）" : "停止生成（Esc）") {
                    await performEscapeCommand()
                }
                .keyboardShortcut(.escape, modifiers: [])
                .disabled(escapeAction == .none)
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

    private var canFocusComposer: Bool {
        guard let scene else { return false }
        return HCWindowCommandPolicy.canFocusComposer(modal: scene.escapeModalState)
    }

    private var escapeAction: HCEscapeStopPolicy.EscapeAction {
        guard let scene else { return .none }
        return HCEscapeStopPolicy.resolveEscapeAction(
            isRunning: scene.isActiveSessionRunning,
            isStopping: scene.isActiveSessionStopping,
            modal: scene.escapeModalState
        )
    }

    private func performFindCommand() {
        guard let scene else { return }
        switch HCWindowCommandPolicy.resolveFindAction(
            selectedTab: scene.selectedTab,
            hasActiveSession: scene.selectedSessionId != nil,
            supportsInChatSearchCommand: scene.hostsSharedInChatSearch,
            modal: scene.escapeModalState
        ) {
        case .inChatSearch:
            scene.sidebarTransientState.inChatSearchVisible = true
            scene.sidebarTransientState.inChatSearchFocusTrigger &+= 1
        case .globalSearch:
            scene.commandPaletteSearchOnly = true
            scene.commandPalettePresented = true
        }
    }

    private func focusComposer() {
        guard let scene, canFocusComposer else { return }
        if scene.sidebarTransientState.inChatSearchVisible {
            scene.sidebarTransientState.inChatSearchVisible = false
            scene.sidebarTransientState.inChatSearchQuery = ""
        }
        if HCShellChromePolicy.section(for: scene.selectedTab) != .chat {
            scene.selectedTab = .chat
        }
        scene.pendingComposerFocusRequest = true
    }

    private func performEscapeCommand() async {
        guard let scene else { return }
        switch escapeAction {
        case .dismissInChatSearch:
            scene.sidebarTransientState.inChatSearchVisible = false
            scene.sidebarTransientState.inChatSearchQuery = ""
        case .stopRun:
            await scene.stopActiveSession()
        case .none:
            break
        }
    }

    private var previousSessionTarget: HCSessionReference? {
        guard let scene, let store else { return nil }
        return Self.resolvePreviousSessionTarget(
            scene: scene,
            store: store,
            historyStore: HCSessionSwitchHistoryStore.shared
        )
    }

    private var canSwitchToPreviousSession: Bool {
        guard let scene else { return false }
        return HCWindowCommandPolicy.canSwitchToPreviousSession(
            hasPreviousSession: previousSessionTarget != nil,
            modal: scene.escapeModalState
        )
    }

    @MainActor
    static func resolvePreviousSessionTarget(
        scene: SceneSession,
        store: AppStore,
        historyStore: HCSessionSwitchHistoryStore = .shared
    ) -> HCSessionReference? {
        historyStore.previousSession(for: scene) { ref in
            HCSessionQuickSwitchSignals.isValidSession(ref, in: store)
        }
    }

    /// Executes `⌘\` cross-workspace toggle back to the prior MRU session and records the round-trip
    /// transition so repeating `⌘\` alternates cleanly between A and B.
    @MainActor
    @discardableResult
    static func performSwitchToPreviousSession(
        scene: SceneSession,
        store: AppStore,
        historyStore: HCSessionSwitchHistoryStore = .shared
    ) async -> HCSessionReference? {
        historyStore.sync(with: scene.environment)
        guard let target = resolvePreviousSessionTarget(scene: scene, store: store, historyStore: historyStore),
              HCWindowCommandPolicy.canSwitchToPreviousSession(
                  hasPreviousSession: true,
                  modal: scene.escapeModalState
              ) else {
            return nil
        }
        historyStore.recordTransition(
            in: scene,
            toWorkspaceJid: target.workspaceJid,
            sessionId: target.sessionId
        )
        historyStore.recordHumanInteraction(
            for: store,
            account: scene.accountSession,
            workspaceJid: target.workspaceJid,
            sessionId: target.sessionId,
            at: scene.environment.now()
        )
        await scene.selectSession(
            workspaceJid: target.workspaceJid,
            sessionId: target.sessionId,
            switchToChat: true
        )
        if HCWindowCommandPolicy.shouldRestoreComposerFocusAfterSessionCycle(
            isMac: HCPlatform.isMac,
            hardwareKeyboardAttached: HCComposerFocusPolicy.hardwareKeyboardAttached,
            modal: scene.escapeModalState
        ) {
            scene.pendingComposerFocusRequest = true
        }
        return target
    }

    private func switchToPreviousSession() async {
        guard let scene, let store else { return }
        _ = await Self.performSwitchToPreviousSession(scene: scene, store: store)
    }

    /// ⌘[ / ⌘]: previous / next session of the current workspace, in stable human-first order (#189, FLP-516).
    /// Intentionally excludes transient local interaction timestamps from traversal order so repeated
    /// `⌘]` presses step linearly `A -> B -> C` instead of bouncing `A <-> B` as each switch updates recency.
    static func cycleSessionOrder(for sessions: [SessionInfo]) -> [String] {
        HCWorkspaceHumanActivityPolicy.sortSessionsHumanFirst(sessions).map(\.id)
    }

    private func cycleSession(_ offset: Int) async {
        guard let scene, let store, let jid = scene.selectedWorkspaceJid,
              let loadedSessions = store.sessionsByWorkspace[jid] else { return }
        let ids = Self.cycleSessionOrder(for: loadedSessions)
        guard let next = HCSessionCycle.adjacent(in: ids, current: scene.selectedSessionId, offset: offset) else { return }
        HCSessionSwitchHistoryStore.shared.recordTransition(
            in: scene,
            toWorkspaceJid: jid,
            sessionId: next
        )
        HCSessionSwitchHistoryStore.shared.recordHumanInteraction(
            for: store,
            account: scene.accountSession,
            workspaceJid: jid,
            sessionId: next,
            at: scene.environment.now()
        )
        await scene.selectSession(workspaceJid: jid, sessionId: next, switchToChat: true)
        if HCWindowCommandPolicy.shouldRestoreComposerFocusAfterSessionCycle(
            isMac: HCPlatform.isMac,
            hardwareKeyboardAttached: HCComposerFocusPolicy.hardwareKeyboardAttached,
            modal: scene.escapeModalState
        ) {
            scene.pendingComposerFocusRequest = true
        }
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
            if let prev = HappyClawWindowCommands.resolvePreviousSessionTarget(scene: scene, store: store),
               let prevWs = store.workspaces.first(where: { $0.jid == prev.workspaceJid }),
               let prevSess = store.sessionsByWorkspace[prev.workspaceJid]?.first(where: { $0.id == prev.sessionId }) {
                let subtitle = prevWs.jid == scene.selectedWorkspaceJid ? "⌘\\" : "\(prevWs.name) · ⌘\\"
                result.append(Entry(id: "prev-session", title: "切回上一会话：\(prevSess.name)", subtitle: subtitle) {
                    HCSessionSwitchHistoryStore.shared.recordTransition(
                        in: scene,
                        toWorkspaceJid: prev.workspaceJid,
                        sessionId: prev.sessionId
                    )
                    Task { await scene.selectSession(workspaceJid: prev.workspaceJid, sessionId: prev.sessionId, switchToChat: true) }
                })
            }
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
                        HCSessionSwitchHistoryStore.shared.recordTransition(
                            in: scene,
                            toWorkspaceJid: ws.jid,
                            sessionId: first.id
                        )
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
                    HCSessionSwitchHistoryStore.shared.recordTransition(
                        in: scene,
                        toWorkspaceJid: ws.jid,
                        sessionId: session.id
                    )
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
