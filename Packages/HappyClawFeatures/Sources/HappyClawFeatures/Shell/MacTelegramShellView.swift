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

#if canImport(AppKit)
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
    // Read once instead of `@AppStorage`: `@AppStorage` subscribes to `UserDefaults.didChangeNotification`
    // (which carries no key), so every draft save or session switch rebuilt the entire macOS shell (Alma PM-468).
    @State private var storedSidebarWidth: Double = {
        let value = UserDefaults.standard.double(forKey: HCMacSidebarWidthPolicy.storageKey)
        return value > 0 ? value : Double(HCMacSidebarWidthPolicy.defaultWidth)
    }()
    @State private var history: HCSectionKeepAlivePolicy?
    // Filtering one section must not change another mounted list's scroll range.
    @State private var queries: [AppTab: String] = [:]
    @State private var showWorkspaceDirectoryMode = false
    @State private var activeFeedScope: SessionFeed.Scope = .all
    @State private var selectedAgentId: String?
    @State private var selectedAutomationId: String?
    @State private var automationPendingRun: AutomationItem?
    @State private var workspaceForIconPicker: WorkspaceGroup?
    @State private var workspacePendingDelete: WorkspaceGroup?
    @State private var workspacePendingRename: WorkspaceGroup?
    @State private var workspaceRenameDraft = ""
    @State private var sessionPendingDelete: (workspaceJid: String, session: SessionInfo)?
    @State private var sessionProtectedFromDelete: (workspaceJid: String, session: SessionInfo, groupName: String)?
    @State private var sessionPendingRename: (workspaceJid: String, session: SessionInfo)?
    @State private var sessionRenameDraft = ""

    private var hasAnyRunningSession: Bool {
        !store.sharedData.streamingSessionKeys.isEmpty
            || store.sharedData.runnerStates.values.contains("running")
    }

    private var activeTab: AppTab {
        HCShellChromePolicy.section(for: scene.selectedTab)
    }

    var body: some View {
        let policy = HCSectionKeepAlivePolicy(selected: activeTab, previous: history)
        NavigationSplitView(columnVisibility: $splitVisibility) {
            VStack(spacing: 0) {
                MacSidebarHeaderView(
                    activeTab: activeTab,
                    workspaces: store.workspaces,
                    feedScope: $activeFeedScope,
                    directoryMode: $showWorkspaceDirectoryMode,
                    onNewSession: {
                        if let wsJid = macActiveTargetWorkspace?.jid { scene.newSessionWorkspaceJid = wsJid }
                    }
                )

                HCSectionStack(policy: policy) { tab in
                    switch tab {
                    case .chat, .workspaces:
                        macWorkspacesSidebarList
                    case .agents:
                        macAgentsSidebarList
                    case .automations:
                        macAutomationsSidebarList
                    case .platform:
                        MacSettingsSidebarView(searchText: queries[.platform] ?? "")
                    }
                }
                .transition(.opacity)
                .animation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion), value: activeTab)
            }
            // Native macOS sidebar search field (Tahoe vibrancy, focus ring & Esc clear).
            .searchable(
                text: searchText(for: activeTab),
                placement: .sidebar,
                prompt: MacSidebarHeaderView.searchPrompt(for: activeTab)
            )
            // No tint: the split view's own sidebar material shows, as in Mail and NetNewsWire.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                MacSidebarSectionBar(activeTab: activeTab, hasRunningSession: hasAnyRunningSession)
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
                guard let width = HCMarkdownTablePolicy.sanitizedWidth(width) else { return }
                if HCMacSidebarWidthPolicy.shouldPersist(measured: width, stored: storedSidebarWidth) {
                    let clamped = HCMacSidebarWidthPolicy.clamp(width)
                    storedSidebarWidth = clamped
                    UserDefaults.standard.set(clamped, forKey: HCMacSidebarWidthPolicy.storageKey)
                }
            }
            .navigationSplitViewColumnWidth(
                min: HCMacSidebarWidthPolicy.min,
                ideal: HCMacSidebarWidthPolicy.clamp(storedSidebarWidth),
                max: HCMacSidebarWidthPolicy.max
            )
        } detail: {
            // Keep-alive is scoped to the sidebar column above: in macOS NavigationSplitView,
            // hidden views in a shared detail ZStack still propagate .toolbar, .navigationTitle,
            // .navigationSubtitle, and .toolbarTitleMenu into the single window toolbar.
            // Detail state (session, scroll anchor, draft, selections, platformPath) lives on SceneSession / shell state.
            detailCanvas(for: activeTab)
        }
        .navigationSplitViewStyle(.balanced)
        .trackSectionHistory(policy, history: $history)
        .sheet(item: $workspaceForIconPicker) { workspace in
            if let account = scene.accountSession, workspace.readOnly != true {
                WorkspaceIconPickerSheet(workspace: workspace, account: account)
                    .frame(minWidth: 360, minHeight: 390)
            }
        }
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
                    let latest = store.sessionsByWorkspace[target.workspaceJid]?.first { $0.id == target.session.id } ?? target.session
                    switch SidebarCustomGroupCoordinator.deleteEligibility(
                        workspaceJid: target.workspaceJid,
                        session: latest,
                        prefs: scene.accountSession?.workspaceSidebarPrefs
                    ) {
                    case .allowed:
                        Task { await store.deleteSession(workspaceJid: target.workspaceJid, sessionId: target.session.id) }
                    case let .protectedInCustomGroup(groupName):
                        sessionProtectedFromDelete = (target.workspaceJid, latest, groupName)
                    }
                }
            }
            Button("取消", role: .cancel) { sessionPendingDelete = nil }
        } message: {
            Text("该会话的对话记录将被删除，不会影响工作区文件与持久记忆。")
        }
        .alert(
            "无法删除会话",
            isPresented: Binding(
                get: { sessionProtectedFromDelete != nil },
                set: { if !$0 { sessionProtectedFromDelete = nil } }
            )
        ) {
            Button("移出分组") {
                guard let target = sessionProtectedFromDelete,
                      let prefs = scene.accountSession?.workspaceSidebarPrefs else { return }
                sessionProtectedFromDelete = nil
                Task {
                    await SidebarCustomGroupCoordinator.moveSessionToGroup(
                        workspaceJid: target.workspaceJid,
                        session: target.session,
                        groupId: nil,
                        store: store,
                        prefs: prefs
                    )
                }
            }
            Button("归档会话") {
                guard let target = sessionProtectedFromDelete,
                      let prefs = scene.accountSession?.workspaceSidebarPrefs else { return }
                sessionProtectedFromDelete = nil
                let key = SessionAddress.runtimeJid(workspaceJid: target.workspaceJid, sessionId: target.session.id)
                prefs.setSessionArchived(true, for: key)
                store.showToast("已归档会话「\(target.session.name)」")
            }
            Button("取消", role: .cancel) { sessionProtectedFromDelete = nil }
        } message: {
            Text(HCSidebarSessionRemovalPolicy.protectionMessage(groupName: sessionProtectedFromDelete?.groupName ?? ""))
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

    private func searchText(for tab: AppTab) -> Binding<String> {
        Binding(get: { queries[tab] ?? "" }, set: { queries[tab] = $0 })
    }

    private func trimmedQuery(for tab: AppTab) -> String {
        (queries[tab] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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
                MacWorkspaceDirectory(
                    query: trimmedQuery(for: .chat),
                    onSetIcon: { workspaceForIconPicker = $0 },
                    onRename: { workspace in
                        workspaceRenameDraft = workspace.name
                        workspacePendingRename = workspace
                    },
                    onDelete: { workspacePendingDelete = $0 },
                    sessionRow: macSessionRow
                )
            } else {
                MacMinimalSessionFeedView(
                    scene: scene,
                    searchText: searchText(for: .chat),
                    activeScope: $activeFeedScope,
                    onRenameSession: { workspaceJid, session in
                        sessionRenameDraft = session.name
                        sessionPendingRename = (workspaceJid, session)
                    },
                    onDeleteSession: { workspaceJid, session in
                        requestDeleteSession(workspaceJid: workspaceJid, session: session)
                    }
                )
            }
        }
    }

    private func macSessionRow(workspace: WorkspaceGroup, session: SessionInfo, isRunningOrStopping: Bool) -> some View {
        let isSelected = scene.selectedWorkspaceJid == workspace.jid && scene.selectedSessionId == session.id
        let isStopping = store.isSessionStopping(workspaceJid: workspace.jid, sessionId: session.id)
        let draft = store.draftText(for: workspace.jid, sessionId: session.id)
        let sessionKey = SessionAddress.runtimeJid(workspaceJid: workspace.jid, sessionId: session.id)
        return HStack(spacing: 9) {
            if isStopping {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 14)
            } else if isRunningOrStopping {
                HCLivePulseDot(color: palette.success, size: 7)
            } else {
                Image(systemName: session.isPinned ? "pin.fill" : (isSelected ? "bubble.left.fill" : "bubble.left"))
                    .font(.caption)
                    .foregroundStyle(session.isPinned ? .orange : (isSelected ? palette.accent : .secondary))
                    .frame(width: 14)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(session.name)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .lineLimit(1)
                    HCLinkedImBadge(groups: session.linkedImGroups)
                    Spacer(minLength: 4)
                    if let rel = HCRelativeTimeFormatter.string(from: session.lastActiveAt ?? session.createdAt) {
                        Text(rel)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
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
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
        .tag(sessionKey)
        .contextMenu {
            if isRunningOrStopping {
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
                requestDeleteSession(workspaceJid: workspace.jid, session: session)
            } label: {
                Label("删除会话", systemImage: "trash")
            }
        }
    }

    private func requestDeleteSession(workspaceJid: String, session: SessionInfo) {
        switch SidebarCustomGroupCoordinator.deleteEligibility(
            workspaceJid: workspaceJid,
            session: session,
            prefs: scene.accountSession?.workspaceSidebarPrefs
        ) {
        case .allowed:
            sessionPendingDelete = (workspaceJid, session)
        case let .protectedInCustomGroup(groupName):
            sessionProtectedFromDelete = (workspaceJid, session, groupName)
        }
    }

    // MARK: - 2. Agents Sidebar

    private var agentAccount: AccountSession? { scene.accountSession.flatMap { $0.isClosed ? nil : $0 } }

    private var filteredAgents: [AgentProfile] {
        agentAccount?.agentDirectory.filteredProfiles(matching: trimmedQuery(for: .agents), includeModelSummary: false) ?? []
    }

    private var resolvedSelectedAgent: AgentProfile? {
        if let id = selectedAgentId, let hit = filteredAgents.first(where: { $0.id == id }) {
            return hit
        }
        return filteredAgents.first
    }

    private var agentSelection: Binding<String?> {
        Binding(
            get: { resolvedSelectedAgent?.id },
            set: { newId in
                if let newId { selectedAgentId = newId }
            }
        )
    }

    private var macAgentsSidebarList: some View {
        List(selection: agentSelection) {
            if agentAccount?.agentDirectory.errorMessage != nil || agentAccount?.canManageAgentProfiles == true {
                Section {
                    AgentDirectoryErrorRow(directory: agentAccount?.agentDirectory)
                    if agentAccount?.canManageAgentProfiles == true {
                        OpenInWebButton(title: "新建智能体", route: .newAgent, systemImage: "plus")
                    }
                }
            }

            Section("智能体（\(filteredAgents.count)）") {
                ForEach(filteredAgents) { profile in
                    HStack(spacing: 10) {
                        if !profile.isBuiltIn, let emoji = profile.avatarEmoji, !emoji.isEmpty {
                            Text(emoji)
                                .font(.title3)
                                .frame(width: 28, height: 28)
                                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(palette.accentSoft))
                        } else {
                            HCBrandMark(size: 28)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(profile.name)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                            Text(profile.modelSummary ?? "默认模型")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .padding(.vertical, 2)
                    .tag(profile.id)
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .task(id: agentAccount?.id) {
            await agentAccount?.loadAgentProfiles()
        }
    }

    // MARK: - 3. Automations Sidebar

    private var filteredAutomations: [AutomationItem] {
        let items = scene.accountSession?.automationsStore.items ?? []
        let trimmedQuery = self.trimmedQuery(for: .automations)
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

    private var automationSelection: Binding<String?> {
        Binding(
            get: { resolvedSelectedAutomation?.id },
            set: { newId in
                if let newId { selectedAutomationId = newId }
            }
        )
    }

    private var macAutomationsSidebarList: some View {
        let ledger = scene.accountSession?.automationsStore
        let errorMessages = [ledger?.overviewError, ledger?.actionError].compactMap { $0 }
        return List(selection: automationSelection) {
            Section {
                OpenInWebButton(title: "新建定时自动化", route: .automations, systemImage: "plus")
                if !errorMessages.isEmpty {
                    AutomationErrorRows(messages: errorMessages)
                }
            }

            Section("定时自动化（\(filteredAutomations.count)）") {
                ForEach(filteredAutomations) { item in
                    macAutomationRow(item)
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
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
        return HStack(spacing: 9) {
            HCTelegramSettingsIcon(
                systemName: item.isActive ? "bolt.badge.clock.fill" : "pause.circle.fill",
                color: item.isActive ? palette.success : palette.textMuted,
                size: 24
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.subheadline.weight(isSelected ? .semibold : .medium))
                    .lineLimit(1)
                Text(scheduleSubtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
        .tag(item.id)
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

    // MARK: - Detail Canvas

    @ViewBuilder
    private func detailCanvas(for tab: AppTab) -> some View {
        switch tab {
        case .chat, .workspaces:
            ChatFeatureView()
        case .agents:
            NavigationStack {
                if let profile = resolvedSelectedAgent {
                    AgentProfileDetailView(profile: profile)
                } else {
                    ContentUnavailableView("选择一个智能体", systemImage: "sparkles")
                        .navigationTitle("智能体")
                }
            }
        case .automations:
            NavigationStack {
                let trimmedQuery = self.trimmedQuery(for: .automations)
                if let item = resolvedSelectedAutomation, let account = scene.accountSession {
                    AutomationDetailView(original: item, account: account)
                } else if !trimmedQuery.isEmpty {
                    ContentUnavailableView.search(text: trimmedQuery)
                        .navigationTitle("自动化")
                } else {
                    ContentUnavailableView {
                        Label("暂无定时自动化", systemImage: "bolt.badge.clock")
                    } description: {
                        Text("创建按 Cron 或固定间隔自动执行的任务。")
                    } actions: {
                        OpenInWebButton(title: "在 Web 中新建定时自动化", route: .automations, systemImage: "plus")
                    }
                    .navigationTitle("自动化")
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
