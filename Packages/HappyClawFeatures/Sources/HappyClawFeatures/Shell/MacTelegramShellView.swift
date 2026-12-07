import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Semantic Telegram macOS 26 style color mapping for Platform / Settings destinations.
enum HCPlatformIconStyle {
    static func color(for destination: PlatformDestination) -> Color {
        switch destination {
        case .appearance: return Color(red: 0.36, green: 0.42, blue: 0.96)       // Indigo Blue
        case .voiceInput: return Color(red: 0.95, green: 0.40, blue: 0.30)       // Coral Orange
        case .settings: return Color(red: 0.44, green: 0.46, blue: 0.50)         // Graphite
        case .inbox: return Color(red: 0.94, green: 0.52, blue: 0.18)
        case .memory: return Color(red: 0.92, green: 0.62, blue: 0.14)           // Amber
        case .workItems: return Color(red: 0.34, green: 0.36, blue: 0.88)        // Royal Indigo
        case .skills: return Color(red: 0.14, green: 0.72, blue: 0.52)           // Emerald
        case .mcpServers: return Color(red: 0.08, green: 0.65, blue: 0.68)       // Teal
        case .plugins: return Color(red: 0.68, green: 0.34, blue: 0.88)          // Violet
        case .channels: return Color(red: 0.16, green: 0.60, blue: 0.95)         // Sky Blue
        case .usage: return Color(red: 0.94, green: 0.52, blue: 0.18)            // Tangerine
        case .monitor: return Color(red: 0.88, green: 0.28, blue: 0.46)          // Rose
        case .webParityRegistry: return Color(red: 0.30, green: 0.56, blue: 0.76) // Slate Blue
        }
    }
}

#if os(macOS)
/// Telegram macOS 26 inspired unified single-sidebar desktop shell:
/// Eliminates nested double sidebars (`TabView` inside `NavigationSplitView`) in favor of:
/// - ONE clean resizable vibrancy sidebar (272–350pt) whose body switches smoothly between
///   Workspaces/Sessions, Agents, Automations, and Telegram-style Settings with a floating
///   4-icon Liquid Glass pill switcher pinned to the sidebar's bottom.
/// - Full-width right detail canvas with optional trailing Inspector (`⌥⌘I`) for Chat.
struct MacTelegramShellView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var splitVisibility: NavigationSplitViewVisibility = .all
    @State private var sidebarSearchText: String = ""
    @State private var selectedFolderFilter: String = "__all__"
    @State private var showWorkspaceDirectoryMode = false
    @State private var selectedAgentId: String?
    @State private var selectedAutomationId: String?
    @State private var automationPendingRun: AutomationItem?
    @State private var creatingAgent = false
    @State private var creatingAutomation = false
    @State private var workspacePendingDelete: WorkspaceGroup?
    @State private var workspacePendingRename: WorkspaceGroup?
    @State private var workspaceRenameDraft = ""
    @State private var sessionPendingDelete: (workspaceJid: String, session: SessionInfo)?
    @State private var sessionPendingRename: (workspaceJid: String, session: SessionInfo)?
    @State private var sessionRenameDraft = ""

    private var hasAnyRunningSession: Bool {
        !store.runningSessions.isEmpty
    }

    private var activeTab: AppTab {
        store.selectedTab == .workspaces ? .chat : store.selectedTab
    }

    private var glassTabItems: [HCGlassTabItem] {
        [
            HCGlassTabItem(id: AppTab.chat.rawValue, title: "对话", systemImage: "bubble.left.and.text.bubble.right.fill", hasBadgeDot: hasAnyRunningSession),
            HCGlassTabItem(id: AppTab.agents.rawValue, title: "智能体", systemImage: "sparkles"),
            HCGlassTabItem(id: AppTab.automations.rawValue, title: "自动化", systemImage: "bolt.badge.clock.fill"),
            HCGlassTabItem(id: AppTab.platform.rawValue, title: "设置", systemImage: "gearshape.fill"),
        ]
    }

    var body: some View {
        @Bindable var bindableStore = store

        NavigationSplitView(columnVisibility: $splitVisibility) {
            VStack(spacing: 0) {
                sidebarTopBar

                Divider().overlay(palette.border.opacity(0.45))

                Group {
                    switch activeTab {
                    case .chat, .workspaces:
                        macWorkspacesSidebarList
                    case .agents:
                        macAgentsSidebarList
                    case .automations:
                        macAutomationsSidebarList
                    case .platform:
                        macTelegramSettingsSidebar
                    }
                }
                .transition(.opacity)
                .animation(HCMotion.resolve(.easeInOut(duration: 0.16), reduceMotion: reduceMotion), value: activeTab)

                // Telegram macOS 26 floating Liquid Glass 4-icon bottom switcher docked inside the single sidebar
                HCGlassTabSwitcherBar(
                    items: glassTabItems,
                    selectedId: activeTab.rawValue
                ) { pickedId in
                    if let next = AppTab(rawValue: pickedId) {
                        store.selectedTab = next
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .padding(.bottom, 12)
            }
            .background(palette.surface.opacity(palette.isDark ? 0.55 : 0.72))
            .navigationSplitViewColumnWidth(min: 280, ideal: 318, max: 392)
        } detail: {
            detailCanvas
                .padding(.leading, HCMacTitleBarInsetPolicy.detailLeadingInset(isSidebarCollapsed: splitVisibility == .detailOnly))
        }
        .navigationSplitViewStyle(.balanced)
        .inspector(isPresented: Binding(
            get: { activeTab == .chat && store.inspectorPresented },
            set: { store.inspectorPresented = $0 }
        )) {
            SessionInspectorView()
                .inspectorColumnWidth(min: 270, ideal: 310, max: 380)
        }
        .sheet(isPresented: $creatingAgent) { AgentEditor().id(store.systemIdentityGeneration) }
        .sheet(isPresented: $creatingAutomation) { AutomationEditorView().id(store.systemIdentityGeneration) }
        .confirmationDialog(
            "删除工作区「\(workspacePendingDelete?.name ?? "")」？",
            isPresented: Binding(
                get: { workspacePendingDelete != nil },
                set: { if !$0 { workspacePendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("删除工作区", role: .destructive) {
                if let target = workspacePendingDelete {
                    workspacePendingDelete = nil
                    Task { await store.deleteWorkspace(jid: target.jid) }
                }
            }
            Button("取消", role: .cancel) { workspacePendingDelete = nil }
        } message: {
            Text("将永久删除该工作区及其下的全部会话记录，此操作不可撤销。")
        }
        .alert(
            "重命名工作区",
            isPresented: Binding(
                get: { workspacePendingRename != nil },
                set: { if !$0 { workspacePendingRename = nil } }
            )
        ) {
            TextField("工作区名称", text: $workspaceRenameDraft)
            Button("取消", role: .cancel) { workspacePendingRename = nil }
            Button("保存") {
                if let target = workspacePendingRename {
                    let next = workspaceRenameDraft
                    workspacePendingRename = nil
                    Task { await store.renameWorkspace(jid: target.jid, name: next) }
                }
            }
        }
        .confirmationDialog(
            "删除会话「\(sessionPendingDelete?.session.name ?? "")」？",
            isPresented: Binding(
                get: { sessionPendingDelete != nil },
                set: { if !$0 { sessionPendingDelete = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("删除会话", role: .destructive) {
                if let target = sessionPendingDelete {
                    sessionPendingDelete = nil
                    Task { await store.deleteSession(workspaceJid: target.workspaceJid, sessionId: target.session.id) }
                }
            }
            Button("取消", role: .cancel) { sessionPendingDelete = nil }
        } message: {
            Text("该会话的对话记录将被删除，不会影响工作区文件与持久记忆。")
        }
        .alert(
            "重命名会话",
            isPresented: Binding(
                get: { sessionPendingRename != nil },
                set: { if !$0 { sessionPendingRename = nil } }
            )
        ) {
            TextField("会话名称（最多 40 字）", text: $sessionRenameDraft)
                .onChange(of: sessionRenameDraft) { _, value in
                    let clamped = SessionNameLimit.clamped(value)
                    if clamped != value { sessionRenameDraft = clamped }
                }
            Button("取消", role: .cancel) { sessionPendingRename = nil }
            Button("保存") {
                if let target = sessionPendingRename {
                    let next = sessionRenameDraft
                    sessionPendingRename = nil
                    Task { await store.renameSession(workspaceJid: target.workspaceJid, sessionId: target.session.id, name: next) }
                }
            }
        } message: {
            Text("会话名称最多 \(SessionNameLimit.maxLength) 字，输入到上限后不能再继续输入。")
        }
    }

    // MARK: - Sidebar Top Search + Action Header

    private var sidebarTopBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(palette.textMuted)
                TextField(searchPlaceholder, text: $sidebarSearchText)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .task(id: !sidebarSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                        // Search must cover sessions on server pages that are not loaded yet.
                        if !sidebarSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            await store.loadAllSessionPages()
                        }
                    }
                if !sidebarSearchText.isEmpty {
                    Button {
                        sidebarSearchText = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.caption)
                            .foregroundStyle(palette.textMuted)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(palette.isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.05))
            )

            Button {
                store.commandPaletteSearchOnly = false
                store.commandPalettePresented = true
            } label: {
                Image(systemName: "command")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 28, height: 28)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(palette.isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04))
                    )
            }
            .buttonStyle(.plain)
            .help("打开命令面板（⌘K）")
            .accessibilityLabel("打开命令面板")

            if activeTab == .chat {
                Button {
                    withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                        showWorkspaceDirectoryMode.toggle()
                    }
                } label: {
                    Image(systemName: showWorkspaceDirectoryMode ? "list.bullet.below.rectangle" : "list.bullet.indent")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(showWorkspaceDirectoryMode ? palette.accent : palette.textSecondary)
                        .frame(width: 28, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(showWorkspaceDirectoryMode ? palette.accentSoft : (palette.isDark ? Color.white.opacity(0.06) : Color.black.opacity(0.04)))
                        )
                }
                .buttonStyle(.plain)
                .help(showWorkspaceDirectoryMode ? "切换到 Telegram 对话流" : "按工作区目录树查看")

                Menu {
                    Button {
                        if let wsJid = macActiveTargetWorkspace?.jid {
                            store.newSessionWorkspaceJid = wsJid
                        }
                    } label: {
                        Label("新建会话（⌘N）", systemImage: "square.and.pencil")
                    }
                    Button {
                        store.showCreateWorkspace = true
                    } label: {
                        Label("新建工作区…", systemImage: "folder.badge.plus")
                    }
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.accent)
                        .frame(width: 28, height: 28)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(palette.accentSoft)
                        )
                }
                .menuStyle(.borderlessButton)
                .frame(width: 28)
                .help("新建会话或工作区")
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, HCMacTitleBarInsetPolicy.sidebarTopClearance)
        .padding(.bottom, 10)
    }

    private var searchPlaceholder: String {
        switch activeTab {
        case .chat, .workspaces: return "搜索工作区或会话"
        case .agents: return "搜索智能体"
        case .automations: return "搜索自动化与工作项"
        case .platform: return "搜索设置与平台能力"
        }
    }

    // MARK: - 1. Chat / Workspaces Sidebar (Telegram-Style Collapsible Groups + Hover Actions)

    private var trimmedQuery: String {
        sidebarSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var filteredWorkspaces: [WorkspaceGroup] {
        guard !trimmedQuery.isEmpty else { return store.workspaces }
        return store.workspaces.filter { ws in
            ws.name.lowercased().contains(trimmedQuery)
                || ws.folder.lowercased().contains(trimmedQuery)
                || (store.sessionsByWorkspace[ws.jid] ?? []).contains {
                    $0.name.lowercased().contains(trimmedQuery)
                        || ($0.lastMessagePreview?.lowercased().contains(trimmedQuery) ?? false)
                }
        }
    }

    private struct MacFeedItem: Identifiable {
        var id: String { "\(workspace.jid)#agent:\(session.id)" }
        let workspace: WorkspaceGroup
        let session: SessionInfo
    }

    private var effectiveMacFolderFilter: String {
        if selectedFolderFilter == "__all__" || selectedFolderFilter == "__pinned__" {
            return selectedFolderFilter
        }
        return store.workspaces.contains(where: { $0.jid == selectedFolderFilter })
            ? selectedFolderFilter
            : "__all__"
    }

    private var macActiveTargetWorkspace: WorkspaceGroup? {
        let activeFilter = effectiveMacFolderFilter
        if activeFilter != "__all__" && activeFilter != "__pinned__",
           let ws = store.workspaces.first(where: { $0.jid == activeFilter }) {
            return ws
        }
        return store.selectedWorkspace ?? store.workspaces.first
    }

    private var macUnifiedFeedItems: [MacFeedItem] {
        let q = trimmedQuery
        let activeFilter = effectiveMacFolderFilter
        var items: [MacFeedItem] = []
        for ws in store.workspaces {
            if activeFilter != "__all__" && activeFilter != "__pinned__" && ws.jid != activeFilter {
                continue
            }
            for session in (store.sessionsByWorkspace[ws.jid] ?? []) {
                guard HCMultiTaskDelegationPolicy.shouldShowSessionInFeed(session, isSearching: !q.isEmpty) else {
                    continue
                }
                if activeFilter == "__pinned__" && !session.isPinned {
                    continue
                }
                if !q.isEmpty {
                    let hit = session.name.lowercased().contains(q)
                        || (session.lastMessagePreview?.lowercased().contains(q) ?? false)
                        || ws.name.lowercased().contains(q)
                    if !hit { continue }
                }
                items.append(MacFeedItem(workspace: ws, session: session))
            }
        }
        return items.sorted { lhs, rhs in
            UnifiedFeedOrdering.precedes(
                lhsWorkspace: lhs.workspace,
                lhsSession: lhs.session,
                lhsId: lhs.id,
                rhsWorkspace: rhs.workspace,
                rhsSession: rhs.session,
                rhsId: rhs.id
            )
        }
    }

    private var macWorkspacesSidebarList: some View {
        let pinnedCount = store.pinnedSessionEntries.count
        return VStack(spacing: 0) {
            if !showWorkspaceDirectoryMode && !store.workspaces.isEmpty {
                // Telegram macOS 26 horizontal folder tabs strip right below search bar
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        macFolderChip(id: "__all__", title: "全部", emoji: nil, systemImage: nil, count: nil, workspace: nil)
                        if pinnedCount > 0 {
                            macFolderChip(id: "__pinned__", title: "已置顶", emoji: nil, systemImage: "pin.fill", count: pinnedCount, workspace: nil)
                        }
                        ForEach(store.workspaces) { ws in
                            let count = store.sessionsByWorkspace[ws.jid]?.count ?? 0
                            macFolderChip(
                                id: ws.jid,
                                title: ws.name,
                                emoji: ws.agentProfileAvatarEmoji,
                                systemImage: nil,
                                count: count > 0 ? count : nil,
                                workspace: ws
                            )
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                }
                Divider().overlay(palette.border.opacity(0.4))
            }

            if showWorkspaceDirectoryMode {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(filteredWorkspaces) { workspace in
                            macWorkspaceSection(workspace)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)
                }
            } else {
                let feed = macUnifiedFeedItems
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 3) {
                        if feed.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: "bubble.left.and.text.bubble.right")
                                    .font(.title2)
                                    .foregroundStyle(palette.textMuted)
                                Text(trimmedQuery.isEmpty ? "暂无对话" : "未找到匹配的对话")
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 44)
                        } else {
                            ForEach(feed) { item in
                                macTelegramFeedRow(item)
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
            }
        }
    }

    @ViewBuilder
    private func macFolderChip(
        id: String,
        title: String,
        emoji: String?,
        systemImage: String?,
        count: Int?,
        workspace: WorkspaceGroup?
    ) -> some View {
        let selected = effectiveMacFolderFilter == id
        let isProtectedHome = (workspace?.isHome == true) || (workspace?.isMyHome == true)

        Button {
            withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                selectedFolderFilter = id
            }
        } label: {
            HStack(spacing: 4) {
                if let emoji, !emoji.isEmpty {
                    Text(emoji).font(.caption2)
                } else if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(selected ? palette.onAccent : .orange)
                }
                Text(title)
                    .font(.caption.weight(selected ? .semibold : .medium))
                    .foregroundStyle(selected ? palette.onAccent : palette.textPrimary)
                    .lineLimit(1)
                if let count {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(selected ? palette.onAccent.opacity(0.85) : palette.textMuted)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4.5)
            .background(
                Capsule()
                    .fill(selected ? palette.accent : (palette.isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.045)))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let workspace {
                Button {
                    store.newSessionWorkspaceJid = workspace.jid
                } label: {
                    Label("新建会话", systemImage: "square.and.pencil")
                }
                if !isProtectedHome {
                    Button {
                        Task { await store.togglePinWorkspace(workspace) }
                    } label: {
                        Label(workspace.isPinned ? "取消置顶工作区" : "置顶工作区", systemImage: workspace.isPinned ? "pin.slash" : "pin")
                    }
                }
                Button {
                    workspaceRenameDraft = workspace.name
                    workspacePendingRename = workspace
                } label: {
                    Label("重命名工作区", systemImage: "pencil")
                }
                if !isProtectedHome {
                    Divider()
                    Button(role: .destructive) {
                        workspacePendingDelete = workspace
                    } label: {
                        Label("删除工作区", systemImage: "trash")
                    }
                }
            }
        }
    }

    private func macTelegramFeedRow(_ item: MacFeedItem) -> some View {
        let workspace = item.workspace
        let session = item.session
        let isSelected = store.selectedWorkspaceJid == workspace.jid && store.selectedSessionId == session.id
        let draft = store.draftText(for: workspace.jid, sessionId: session.id)
        let showWsBadge = effectiveMacFolderFilter == "__all__" || effectiveMacFolderFilter == "__pinned__"

        let isRunning = store.isSessionRunning(workspaceJid: workspace.jid, sessionId: session.id)
        let isStopping = store.isSessionStopping(workspaceJid: workspace.jid, sessionId: session.id)

        return HCTelegramSelectableRow(isSelected: isSelected, cornerRadius: 11) {
            Task {
                await store.selectSession(workspaceJid: workspace.jid, sessionId: session.id, switchToChat: false)
            }
        } content: {
            HStack(alignment: .center, spacing: 10) {
                macWorkspaceAvatar(workspace: workspace, isRunning: isRunning)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 5) {
                        Text(session.name)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                        HCLinkedImBadge(groups: session.linkedImGroups)
                        if showWsBadge {
                            Text(workspace.name)
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(palette.textSecondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.055)))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if session.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.orange)
                        }
                        if let rel = HCRelativeTimeFormatter.string(from: session.lastActiveAt ?? session.createdAt) {
                            Text(rel)
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundStyle(palette.textMuted)
                        }
                    }

                    if let draft {
                        Text("[草稿] \(draft)")
                            .font(.caption)
                            .foregroundStyle(palette.accent)
                            .lineLimit(2)
                    } else if isStopping {
                        Text("正在停止当前生成…")
                            .font(.caption)
                            .foregroundStyle(palette.warning)
                            .lineLimit(1)
                    } else if isRunning {
                        Text("正在思考与生成回复…")
                            .font(.caption)
                            .foregroundStyle(palette.accent)
                            .lineLimit(1)
                    } else if let preview = session.lastMessagePreview, !preview.isEmpty {
                        Text(InlineMarkdown.plainPreview(preview))
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(2)
                    } else {
                        Text("点击继续对话")
                            .font(.caption)
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(1)
                    }
                }
            }
            .padding(.vertical, 2)
        }
        .contextMenu {
            if isRunning || isStopping {
                Button {
                    Task { _ = await store.interruptSession(workspaceJid: workspace.jid, sessionId: session.id) }
                } label: {
                    Label(isStopping ? "正在停止…" : "中断当前生成", systemImage: "stop.circle")
                }
                .disabled(isStopping)
                Divider()
            }
            Button {
                Task { await store.togglePinSession(workspaceJid: workspace.jid, session: session) }
            } label: {
                Label(session.isPinned ? "取消置顶会话" : "置顶会话", systemImage: session.isPinned ? "pin.slash" : "pin")
            }
            Button {
                sessionRenameDraft = session.name
                sessionPendingRename = (workspace.jid, session)
            } label: {
                Label("重命名会话", systemImage: "pencil")
            }
            if workspace.readOnly != true, session.isImBindable {
                Button {
                    store.imBindingTarget = .session(workspaceJid: workspace.jid, sessionId: session.id, sessionName: session.name)
                } label: {
                    Label("飞书 / IM 绑定", systemImage: "paperplane")
                }
            }
            Divider()
            Button(role: .destructive) {
                sessionPendingDelete = (workspace.jid, session)
            } label: {
                Label("删除会话", systemImage: "trash")
            }
        }
    }

    private func macWorkspaceAvatar(workspace: WorkspaceGroup, isRunning: Bool) -> some View {
        let isProtectedHome = (workspace.isHome == true) || (workspace.isMyHome == true)
        let swatches: [Color] = [
            Color(red: 0.24, green: 0.56, blue: 0.96),
            Color(red: 0.16, green: 0.70, blue: 0.52),
            Color(red: 0.56, green: 0.40, blue: 0.92),
            Color(red: 0.92, green: 0.44, blue: 0.30),
            Color(red: 0.88, green: 0.60, blue: 0.16),
            Color(red: 0.14, green: 0.64, blue: 0.72),
            Color(red: 0.86, green: 0.34, blue: 0.56),
        ]
        let hash = workspace.name.unicodeScalars.reduce(0) { ($0 &* 31) &+ Int($1.value) }
        let tint = swatches[Int(hash.magnitude % UInt(swatches.count))]
        let monogram = String(workspace.name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)).uppercased()

        return ZStack(alignment: .bottomTrailing) {
            if isProtectedHome {
                HCBrandMark(size: 38)
            } else if let emoji = workspace.agentProfileAvatarEmoji, !emoji.isEmpty {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(tint.opacity(palette.isDark ? 0.26 : 0.14))
                    Text(emoji).font(.system(size: 20))
                }
                .frame(width: 38, height: 38)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [tint.opacity(0.88), tint.opacity(0.62)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                    Text(monogram.isEmpty ? "H" : monogram)
                        .font(.system(size: 15, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                }
                .frame(width: 38, height: 38)
            }
            if isRunning {
                Circle()
                    .fill(palette.success)
                    .frame(width: 10, height: 10)
                    .overlay(Circle().stroke(palette.surface, lineWidth: 1.8))
                    .offset(x: 2, y: 2)
            }
        }
    }

    @ViewBuilder
    private func macWorkspaceSection(_ workspace: WorkspaceGroup) -> some View {
        let isProtectedHome = (workspace.isHome == true) || (workspace.isMyHome == true)
        let isSearching = !trimmedQuery.isEmpty
        let isExpanded = isSearching || store.isWorkspaceExpanded(workspace.jid)
        let sessions = matchedSessions(in: workspace)
        let limit = isSearching ? sessions.count : store.visibleSessionLimit(for: workspace.jid)
        let visible = Array(sessions.prefix(limit))
        let remaining = max(0, sessions.count - visible.count) + (isSearching ? 0 : store.unloadedSessionCount(in: workspace.jid))

        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                        store.toggleWorkspaceExpanded(workspace.jid)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(palette.textMuted)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        if let emoji = workspace.agentProfileAvatarEmoji, !emoji.isEmpty {
                            Text(emoji).font(.subheadline)
                        } else {
                            HCBrandMark(size: 17)
                        }
                        Text(workspace.name)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                        if workspace.isPinned && !isProtectedHome {
                            Image(systemName: "pin.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(.orange)
                        }
                        Spacer(minLength: 4)
                        Text("\(sessions.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(palette.textMuted)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button {
                    store.newSessionWorkspaceJid = workspace.jid
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.textMuted)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("在「\(workspace.name)」新建会话")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .contextMenu {
                if !isProtectedHome {
                    Button {
                        Task { await store.togglePinWorkspace(workspace) }
                    } label: {
                        Label(workspace.isPinned ? "取消置顶工作区" : "置顶工作区", systemImage: workspace.isPinned ? "pin.slash" : "pin")
                    }
                }
                Button {
                    store.newSessionWorkspaceJid = workspace.jid
                } label: {
                    Label("新建会话", systemImage: "square.and.pencil")
                }
                Button("绑定智能体", systemImage: "person.crop.circle.badge.checkmark") {
                    store.profileBindingWorkspaceJid = workspace.jid
                }
                if workspace.readOnly != true {
                    Button("绑定飞书 / IM 话题群", systemImage: "paperplane") {
                        store.imBindingTarget = .workspace(workspaceJid: workspace.jid, workspaceName: workspace.name)
                    }
                }
                Button {
                    workspaceRenameDraft = workspace.name
                    workspacePendingRename = workspace
                } label: {
                    Label("重命名工作区", systemImage: "pencil")
                }
                if !isProtectedHome {
                    Divider()
                    Button(role: .destructive) {
                        workspacePendingDelete = workspace
                    } label: {
                        Label("删除工作区", systemImage: "trash")
                    }
                }
            }

            if isExpanded {
                ForEach(visible) { session in
                    macSessionRow(workspace: workspace, session: session)
                }
                if remaining > 0 {
                    Button {
                        withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                            store.showMoreSessions(in: workspace.jid)
                        }
                    } label: {
                        Text("展开更多（剩余 \(remaining) 条）")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func macSessionRow(workspace: WorkspaceGroup, session: SessionInfo) -> some View {
        let isSelected = store.selectedWorkspaceJid == workspace.jid && store.selectedSessionId == session.id
        let isRunning = store.isSessionRunning(workspaceJid: workspace.jid, sessionId: session.id)
        let isStopping = store.isSessionStopping(workspaceJid: workspace.jid, sessionId: session.id)
        let draft = store.draftText(for: workspace.jid, sessionId: session.id)
        return HCTelegramSelectableRow(isSelected: isSelected, cornerRadius: 10) {
            Task {
                await store.selectSession(workspaceJid: workspace.jid, sessionId: session.id, switchToChat: false)
            }
        } content: {
            HStack(spacing: 9) {
                if isStopping {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 14)
                } else if isRunning {
                    HCLivePulseDot(color: palette.success, size: 7)
                } else {
                    Image(systemName: session.isPinned ? "pin.fill" : (isSelected ? "bubble.left.fill" : "bubble.left"))
                        .font(.caption)
                        .foregroundStyle(session.isPinned ? .orange : (isSelected ? palette.accent : palette.textMuted))
                        .frame(width: 14)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(session.name)
                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                        HCLinkedImBadge(groups: session.linkedImGroups)
                        Spacer(minLength: 4)
                        if let rel = HCRelativeTimeFormatter.string(from: session.lastActiveAt ?? session.createdAt) {
                            Text(rel)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(palette.textMuted)
                        }
                    }
                    if let draft {
                        Text("[草稿] \(draft)")
                            .font(.caption2)
                            .foregroundStyle(palette.accent)
                            .lineLimit(1)
                    } else if let preview = session.lastMessagePreview, !preview.isEmpty {
                        Text(InlineMarkdown.plainPreview(preview))
                            .font(.caption2)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .contextMenu {
            if isRunning || isStopping {
                Button {
                    Task { _ = await store.interruptSession(workspaceJid: workspace.jid, sessionId: session.id) }
                } label: {
                    Label(isStopping ? "正在停止…" : "中断当前生成", systemImage: "stop.circle")
                }
                .disabled(isStopping)
                Divider()
            }
            Button {
                Task { await store.togglePinSession(workspaceJid: workspace.jid, session: session) }
            } label: {
                Label(session.isPinned ? "取消置顶会话" : "置顶会话", systemImage: session.isPinned ? "pin.slash" : "pin")
            }
            Button {
                sessionRenameDraft = session.name
                sessionPendingRename = (workspace.jid, session)
            } label: {
                Label("重命名会话", systemImage: "pencil")
            }
            if workspace.readOnly != true, session.isImBindable {
                Button {
                    store.imBindingTarget = .session(workspaceJid: workspace.jid, sessionId: session.id, sessionName: session.name)
                } label: {
                    Label("飞书 / IM 绑定", systemImage: "paperplane")
                }
            }
            Divider()
            Button(role: .destructive) {
                sessionPendingDelete = (workspace.jid, session)
            } label: {
                Label("删除会话", systemImage: "trash")
            }
        }
    }

    private func matchedSessions(in workspace: WorkspaceGroup) -> [SessionInfo] {
        let sessions = store.sessionsByWorkspace[workspace.jid] ?? []
        guard !trimmedQuery.isEmpty else { return sessions }
        if workspace.name.lowercased().contains(trimmedQuery) || workspace.folder.lowercased().contains(trimmedQuery) {
            return sessions
        }
        return sessions.filter {
            $0.name.lowercased().contains(trimmedQuery)
                || ($0.lastMessagePreview?.lowercased().contains(trimmedQuery) ?? false)
        }
    }

    // MARK: - 2. Agents Sidebar

    private var filteredAgents: [AgentProfile] {
        guard !trimmedQuery.isEmpty else { return store.agentProfiles }
        return store.agentProfiles.filter {
            $0.name.lowercased().contains(trimmedQuery)
                || ($0.identityPrompt?.lowercased().contains(trimmedQuery) ?? false)
        }
    }

    private var resolvedSelectedAgent: AgentProfile? {
        if let id = selectedAgentId, let hit = filteredAgents.first(where: { $0.id == id }) {
            return hit
        }
        return filteredAgents.first
    }

    private var macAgentsSidebarList: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                DomainLoadErrorRow(keys: ["agents", "agentEdit"])
                if store.canManageCapabilities {
                    Button("新建智能体", systemImage: "plus") { creatingAgent = true }.frame(minHeight: 44)
                }
                ForEach(filteredAgents) { profile in
                    let isSelected = resolvedSelectedAgent?.id == profile.id
                    HCTelegramSelectableRow(isSelected: isSelected) {
                        selectedAgentId = profile.id
                    } content: {
                        HStack(spacing: 10) {
                            if !profile.isBuiltIn, let emoji = profile.avatarEmoji, !emoji.isEmpty {
                                Text(emoji)
                                    .font(.title3)
                                    .frame(width: 32, height: 32)
                                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.accentSoft))
                            } else {
                                HCBrandMark(size: 32)
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(profile.name)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(1)
                                Text(profile.modelSummary ?? "默认模型")
                                    .font(.caption2)
                                    .foregroundStyle(palette.textMuted)
                                    .lineLimit(1)
                            }
                        }
                    }
                }
            }
            .padding(8)
        }
        .task {
            await store.loadAgentsIfNeeded()
        }
    }

    // MARK: - 3. Automations Sidebar

    private var filteredAutomations: [AutomationItem] {
        guard !trimmedQuery.isEmpty else { return store.automations }
        return store.automations.filter {
            $0.name.lowercased().contains(trimmedQuery)
                || ($0.prompt?.lowercased().contains(trimmedQuery) ?? false)
        }
    }

    private var resolvedSelectedAutomation: AutomationItem? {
        if let id = selectedAutomationId, let hit = filteredAutomations.first(where: { $0.id == id }) {
            return hit
        }
        return filteredAutomations.first
    }

    private var macAutomationsSidebarList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 6) {
                Button("新建定时自动化", systemImage: "plus") { creatingAutomation = true }.frame(minHeight: 44)
                DomainLoadErrorRow(keys: ["automations", "automationAction"])
                Text("定时自动化（\(filteredAutomations.count)）")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textMuted)
                    .padding(.horizontal, 10)
                    .padding(.top, 6)

                ForEach(filteredAutomations) { item in
                    macAutomationRow(item)
                }
            }
            .padding(8)
        }
        .task {
            await store.loadAutomationsAndWorkItemsIfNeeded()
        }
        .confirmationDialog(
            "确认立即运行自动化「\(automationPendingRun?.name ?? "")」？",
            isPresented: Binding(
                get: { automationPendingRun != nil },
                set: { if !$0 { automationPendingRun = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("立即运行") {
                if let target = automationPendingRun {
                    automationPendingRun = nil
                    Task { await store.runAutomationNow(target) }
                }
            }
            Button("取消", role: .cancel) { automationPendingRun = nil }
        } message: {
            Text("该操作会立即向服务端触发一次真实执行，可能消耗模型额度或产生外部副作用。")
        }
    }

    private func macAutomationRow(_ item: AutomationItem) -> some View {
        let isSelected = resolvedSelectedAutomation?.id == item.id
        let scheduleSubtitle: String = item.schedule?.displaySummary ?? item.status
        return HCTelegramSelectableRow(isSelected: isSelected) {
            selectedAutomationId = item.id
        } content: {
            HStack(spacing: 9) {
                HCTelegramSettingsIcon(
                    systemName: item.isActive ? "bolt.badge.clock.fill" : "pause.circle.fill",
                    color: item.isActive ? palette.success : palette.textMuted,
                    size: 26
                )
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name)
                        .font(.subheadline.weight(isSelected ? .semibold : .medium))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    Text(scheduleSubtitle)
                        .font(.caption2)
                        .foregroundStyle(palette.textMuted)
                        .lineLimit(1)
                }
            }
        }
        .contextMenu {
            Button {
                automationPendingRun = item
            } label: {
                Label("立即运行一次…", systemImage: "play.fill")
            }
            Button {
                Task { await store.toggleAutomation(item) }
            } label: {
                Label(item.isActive ? "暂停自动化" : "恢复自动化", systemImage: item.isActive ? "pause.circle" : "play.circle")
            }
        }
    }

    // MARK: - 4. Telegram macOS 26 Style Settings Sidebar (Profile Header + Colored Rounded-Square Icons)

    private let settingsCategories: [FeatureCategory] = [
        .personalization,
        .knowledgeAndTasks,
        .capabilities,
        .observability,
    ]

    private var macTelegramSettingsSidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HCTelegramSelectableRow(isSelected: store.selectedPlatformDestination == .inbox) {
                    store.openPlatformDestination(.inbox)
                } content: {
                    HStack {
                        Label("待处理收件箱", systemImage: "tray")
                        Spacer()
                        Text("\(store.pendingInboxCount)").monospacedDigit()
                    }
                    .frame(minHeight: 44)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("待处理收件箱，\(store.pendingInboxCount) 项")
                }
                DomainLoadErrorRow(keys: store.domainErrors.keys.sorted())
                // Telegram-style Account Profile Card
                HCTelegramSelectableRow(
                    isSelected: store.selectedPlatformDestination == .settings,
                    cornerRadius: 12
                ) {
                    store.selectedPlatformDestination = .settings
                } content: {
                    HStack(spacing: 12) {
                        HCBrandMark(size: 44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(store.currentUser?.displayName ?? store.currentUser?.username ?? "HappyClaw")
                                .font(.headline)
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(1)
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(store.wsConnected ? palette.success : palette.warning)
                                    .frame(width: 7, height: 7)
                                Text(store.isDemoMode ? "Demo 体验模式" : (store.wsConnected ? "实时在线" : "重连中"))
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                            }
                        }
                        Spacer()
                    }
                    .padding(.vertical, 2)
                }

                ForEach(settingsCategories, id: \.self) { category in
                    let items = FeatureRegistry.features(in: category).filter { desc in
                        guard !trimmedQuery.isEmpty else { return true }
                        return desc.title.lowercased().contains(trimmedQuery)
                            || desc.subtitle.lowercased().contains(trimmedQuery)
                    }
                    if !items.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(category.rawValue)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(palette.textMuted)
                                .padding(.horizontal, 10)
                                .padding(.bottom, 2)

                            ForEach(items) { descriptor in
                                if let dest = descriptor.platformDestination {
                                    let selected = (store.selectedPlatformDestination ?? .appearance) == dest
                                    HCTelegramSelectableRow(isSelected: selected) {
                                        store.selectedPlatformDestination = dest
                                    } content: {
                                        HStack(spacing: 10) {
                                            HCTelegramSettingsIcon(
                                                systemName: descriptor.systemImage,
                                                color: HCPlatformIconStyle.color(for: dest),
                                                size: 26
                                            )
                                            VStack(alignment: .leading, spacing: 1) {
                                                Text(descriptor.title)
                                                    .font(.subheadline.weight(selected ? .semibold : .medium))
                                                    .foregroundStyle(palette.textPrimary)
                                                    .lineLimit(1)
                                            }
                                            Spacer(minLength: 4)
                                            Image(systemName: "chevron.right")
                                                .font(.system(size: 10, weight: .semibold))
                                                .foregroundStyle(palette.textMuted.opacity(0.6))
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(8)
        }
        .task(id: store.selectedWorkspaceJid) {
            await store.loadPlatformOverviewIfNeeded()
            await store.refreshInbox()
        }
    }

    // MARK: - Detail Canvas

    @ViewBuilder
    private var detailCanvas: some View {
        switch activeTab {
        case .chat, .workspaces:
            ChatFeatureView()
        case .agents:
            NavigationStack {
                if let profile = resolvedSelectedAgent {
                    AgentProfileDetailView(profile: profile)
                } else {
                    ContentUnavailableView("选择一个智能体", systemImage: "sparkles")
                }
            }
        case .automations:
            NavigationStack {
                if let item = resolvedSelectedAutomation {
                    AutomationDetailView(original: item)
                } else {
                    AutomationsFeatureView()
                }
            }
        case .platform:
            NavigationStack(path: Bindable(store).platformPath) {
                PlatformDestinationRouterView(destination: store.selectedPlatformDestination ?? .appearance)
                    .navigationDestination(for: PlatformDestination.self) { dest in
                        PlatformDestinationRouterView(destination: dest)
                    }
            }
        }
    }
}
#endif

/// Shared platform destination router reused by `PlatformHubView` (iOS/iPad/Duo) and `MacTelegramShellView` (macOS).
struct PlatformDestinationRouterView: View {
    let destination: PlatformDestination

    var body: some View {
        switch destination {
        case .inbox:
            PendingInboxView()
        case .memory:
            MemoryFeatureView()
        case .workItems:
            WorkItemsStandaloneView()
        case .skills:
            SkillsFeatureView()
        case .mcpServers:
            McpServersFeatureView()
        case .plugins:
            PluginsFeatureView()
        case .channels:
            ChannelsFeatureView()
        case .usage:
            UsageBillingFeatureView()
        case .monitor:
            MonitorFeatureView()
        case .appearance:
            AppearanceSettingsView()
        case .voiceInput:
            VoiceInputSettingsView()
        case .settings:
            AccountSettingsView()
        case .webParityRegistry:
            WebParityRegistryView()
        }
    }
}
