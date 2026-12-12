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
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var splitVisibility: NavigationSplitViewVisibility = .all
    @AppStorage(HCMacSidebarWidthPolicy.storageKey) private var storedSidebarWidth: Double = Double(HCMacSidebarWidthPolicy.defaultWidth)
    @State private var sidebarSearchText: String = ""
    @State private var showWorkspaceDirectoryMode = false
    @State private var activeFeedScope: SessionFeed.Scope = .all
    @State private var selectedAgentId: String?
    @State private var selectedAutomationId: String?
    @State private var automationPendingRun: AutomationItem?
    @State private var workspacePendingDelete: WorkspaceGroup?
    @State private var workspacePendingRename: WorkspaceGroup?
    @State private var workspaceRenameDraft = ""
    @State private var sessionPendingDelete: (workspaceJid: String, session: SessionInfo)?
    @State private var sessionPendingRename: (workspaceJid: String, session: SessionInfo)?
    @State private var sessionRenameDraft = ""

    private var hasAnyRunningSession: Bool {
        !store.sharedData.streamingSessionKeys.isEmpty
            || store.sharedData.runnerStates.values.contains("running")
    }

    private var activeTab: AppTab {
        scene.selectedTab == .workspaces ? .chat : scene.selectedTab
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $splitVisibility) {
            VStack(spacing: 0) {
                MacSidebarHeaderView(
                    activeTab: activeTab,
                    hasRunningSession: hasAnyRunningSession,
                    searchText: $sidebarSearchText,
                    feedScope: $activeFeedScope,
                    directoryMode: $showWorkspaceDirectoryMode,
                    onNewSession: {
                        if let wsJid = macActiveTargetWorkspace?.jid { scene.newSessionWorkspaceJid = wsJid }
                    }
                )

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
                .animation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion), value: activeTab)
            }
            .background(palette.surface.opacity(palette.isDark ? 0.55 : 0.72))
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                if HCMacSidebarWidthPolicy.shouldPersist(measured: width, stored: storedSidebarWidth) {
                    storedSidebarWidth = HCMacSidebarWidthPolicy.clamp(width)
                }
            }
            .navigationSplitViewColumnWidth(
                min: HCMacSidebarWidthPolicy.min,
                ideal: HCMacSidebarWidthPolicy.clamp(storedSidebarWidth),
                max: HCMacSidebarWidthPolicy.max
            )
        } detail: {
            detailCanvas
                .padding(.leading, HCMacTitleBarInsetPolicy.detailLeadingInset(isSidebarCollapsed: splitVisibility == .detailOnly))
        }
        .navigationSplitViewStyle(.balanced)
        .inspector(isPresented: Binding(
            get: { activeTab == .chat && scene.inspectorPresented },
            set: { scene.inspectorPresented = $0 }
        )) {
            SessionInspectorView()
                .inspectorColumnWidth(min: 270, ideal: 310, max: 380)
        }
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

    private var macActiveTargetWorkspace: WorkspaceGroup? {
        if case .workspace(let jid) = activeFeedScope,
           let ws = store.workspaces.first(where: { $0.jid == jid }) {
            return ws
        }
        return scene.selectedWorkspace ?? store.workspaces.first
    }

    private var macWorkspacesSidebarList: some View {
        VStack(spacing: 0) {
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
                MacMinimalSessionFeedView(
                    scene: scene,
                    searchText: $sidebarSearchText,
                    activeScope: $activeFeedScope,
                    onRenameSession: { workspaceJid, session in
                        sessionRenameDraft = session.name
                        sessionPendingRename = (workspaceJid, session)
                    },
                    onDeleteSession: { workspaceJid, session in
                        sessionPendingDelete = (workspaceJid, session)
                    }
                )
            }
        }
    }

    @ViewBuilder
    private func macWorkspaceSection(_ workspace: WorkspaceGroup) -> some View {
        let isProtectedHome = (workspace.isHome == true) || (workspace.isMyHome == true)
        let isSearching = !trimmedQuery.isEmpty
        let isExpanded = isSearching || scene.isWorkspaceExpanded(workspace.jid)
        let sessions = matchedSessions(in: workspace)
        let limit = isSearching ? sessions.count : store.visibleSessionLimit(for: workspace.jid)
        let visible = Array(sessions.prefix(limit))
        let remaining = max(0, sessions.count - visible.count) + (isSearching ? 0 : store.unloadedSessionCount(in: workspace.jid))

        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Button {
                    withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                        scene.toggleWorkspaceExpanded(workspace.jid)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "chevron.right")
                            .hcFont(.micro, weight: .bold)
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
                                .hcFont(.micro, weight: .regular)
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
                    scene.newSessionWorkspaceJid = workspace.jid
                } label: {
                    Image(systemName: "plus")
                        .hcFont(.micro, weight: .semibold)
                        .dynamicTypeSize(...DynamicTypeSize.xxxLarge) // glyph sits in a fixed-size control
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
                    scene.newSessionWorkspaceJid = workspace.jid
                } label: {
                    Label("新建会话", systemImage: "square.and.pencil")
                }
                Button("绑定智能体", systemImage: "person.crop.circle.badge.checkmark") {
                    scene.profileBindingWorkspaceJid = workspace.jid
                }
                if workspace.readOnly != true {
                    Button("绑定飞书 / IM 话题群", systemImage: "paperplane") {
                        scene.imBindingTarget = .workspace(workspaceJid: workspace.jid, workspaceName: workspace.name)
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
        let isSelected = scene.selectedWorkspaceJid == workspace.jid && scene.selectedSessionId == session.id
        let isRunning = store.isSessionRunning(workspaceJid: workspace.jid, sessionId: session.id)
        let isStopping = store.isSessionStopping(workspaceJid: workspace.jid, sessionId: session.id)
        let draft = store.draftText(for: workspace.jid, sessionId: session.id)
        return HCTelegramSelectableRow(isSelected: isSelected, cornerRadius: 10) {
            scene.openSessionFromUserAction(workspaceJid: workspace.jid, sessionId: session.id)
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
                    scene.imBindingTarget = .session(workspaceJid: workspace.jid, sessionId: session.id, sessionName: session.name)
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

    private var agentAccount: AccountSession? { scene.accountSession.flatMap { $0.isClosed ? nil : $0 } }

    private var filteredAgents: [AgentProfile] {
        agentAccount?.agentDirectory.filteredProfiles(matching: trimmedQuery, includeModelSummary: false) ?? []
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
                AgentDirectoryErrorRow(directory: agentAccount?.agentDirectory)
                if agentAccount?.canManageAgentProfiles == true {
                    OpenInWebButton(title: "新建智能体", route: .newAgent, systemImage: "plus")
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
        .task(id: agentAccount?.id) {
            await agentAccount?.loadAgentProfiles()
        }
    }

    // MARK: - 3. Automations Sidebar

    private var filteredAutomations: [AutomationItem] {
        let items = scene.accountSession?.automationsStore.items ?? []
        guard !trimmedQuery.isEmpty else { return items }
        return items.filter {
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
                OpenInWebButton(title: "新建定时自动化", route: .automations, systemImage: "plus")
                let ledger = scene.accountSession?.automationsStore
                AutomationErrorRows(messages: [ledger?.overviewError, ledger?.actionError].compactMap { $0 })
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
        .task(id: scene.accountSession?.id) { await scene.accountSession?.loadAutomations() }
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
                    Task { [account = scene.accountSession] in await account?.runAutomationNow(target) }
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
                Task { [account = scene.accountSession] in await account?.toggleAutomation(item) }
            } label: {
                Label(item.isActive ? "暂停自动化" : "恢复自动化", systemImage: item.isActive ? "pause.circle" : "play.circle")
            }
        }
    }

    // MARK: - 4. Telegram macOS 26 Style Settings Sidebar (Profile Header + Colored Rounded-Square Icons)

    private var macTelegramSettingsSidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HCTelegramSelectableRow(isSelected: scene.selectedPlatformDestination == .inbox) {
                    scene.openPlatformDestination(.inbox)
                } content: {
                    HStack {
                        Label("待处理收件箱", systemImage: "tray")
                        Spacer()
                        Text("\(store.pendingInboxBadgeCount)").monospacedDigit()
                    }
                    .frame(minHeight: 44)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("待处理收件箱，\(store.pendingInboxBadgeCount) 项")
                }
                DomainLoadErrorRow(keys: store.domainErrors.keys.sorted())
                // Telegram-style Account Profile Card
                HCTelegramSelectableRow(
                    isSelected: scene.selectedPlatformDestination == .settings,
                    cornerRadius: 12
                ) {
                    scene.selectedPlatformDestination = .settings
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
                                Text(store.wsConnected ? "实时在线" : "重连中")
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                            }
                        }
                        Spacer()
                    }
                    .padding(.vertical, 2)
                }

                ForEach(PlatformMenu.sidebarCategories, id: \.self) { category in
                    let items = PlatformMenu.entries(in: category, matching: sidebarSearchText)
                    if !items.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(category.rawValue)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(palette.textMuted)
                                .padding(.horizontal, 10)
                                .padding(.bottom, 2)

                            ForEach(items) { entry in
                                let dest = entry.destination
                                let selected = (scene.selectedPlatformDestination ?? .appearance) == dest
                                HCTelegramSelectableRow(isSelected: selected) {
                                    scene.selectedPlatformDestination = dest
                                } content: {
                                    HStack(spacing: 10) {
                                        HCTelegramSettingsIcon(
                                            systemName: entry.systemImage,
                                            color: HCPlatformIconStyle.color(for: dest),
                                            size: 26
                                        )
                                        Text(entry.title)
                                            .font(.subheadline.weight(selected ? .semibold : .medium))
                                            .foregroundStyle(palette.textPrimary)
                                            .lineLimit(1)
                                        Spacer(minLength: 4)
                                        Image(systemName: "chevron.right")
                                            .hcFont(.micro, weight: .semibold)
                                            .foregroundStyle(palette.textMuted.opacity(0.6))
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(8)
        }
        .task(id: scene.selectedWorkspaceJid) {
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
                if let item = resolvedSelectedAutomation, let account = scene.accountSession {
                    AutomationDetailView(original: item, account: account)
                } else {
                    AutomationsFeatureView()
                }
            }
        case .platform:
            NavigationStack(path: Bindable(scene).platformPath) {
                PlatformDestinationRouterView(destination: scene.selectedPlatformDestination ?? .appearance)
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
            WebHandoffView(title: "Skills", summary: "Skill 的安装、启用和管理在 HappyClaw Web 中完成。", route: .skills)
        case .mcpServers:
            WebHandoffView(title: "MCP Servers", summary: "MCP Server 的添加、编辑和启用在 HappyClaw Web 中完成。", route: .mcpServers)
        case .plugins:
            WebHandoffView(title: "Plugins", summary: "插件市场与插件管理在 HappyClaw Web 中完成。", route: .plugins)
        case .channels:
            ChannelsHandoffView()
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
        }
    }
}
