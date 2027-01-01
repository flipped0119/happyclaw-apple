#if canImport(AppKit)
import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

struct MacWorkspaceDirectory<SessionRow: View>: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @State private var mode: HCWorkspaceSidebarFilterMode = .all
    @State private var manualFilter = false
    @State private var archivedExpanded = false

    let query: String
    let onSetIcon: (WorkspaceGroup) -> Void
    let onRename: (WorkspaceGroup) -> Void
    let onDelete: (WorkspaceGroup) -> Void
    let sessionRow: (WorkspaceGroup, SessionInfo, Bool) -> SessionRow

    private var sessionSelection: Binding<String?> {
        Binding(
            get: { scene.activeSessionKey },
            set: { newKey in
                guard let newKey, newKey != scene.activeSessionKey else { return }
                let parsed = SessionAddress.split(newKey)
                guard let sessionId = parsed.sessionId else { return }
                scene.openSessionFromUserAction(workspaceJid: parsed.workspaceJid, sessionId: sessionId)
            }
        )
    }

    var body: some View {
        let account = scene.accountSession
        let prefs = account?.workspaceSidebarPrefs
        let projection = WorkspaceSidebarProjection(
            store: store, account: account, mode: mode, query: query, manualOpen: manualFilter
        )
        let actions = MacWorkspaceActions(
            onSetIcon: onSetIcon, onRename: onRename, onDelete: onDelete, sessionRow: sessionRow
        )
        List(selection: sessionSelection) {
            if query.isEmpty {
                WorkspaceAttentionSectionView(result: projection.attention, avatarJids: projection.avatarJids, prefs: prefs) { item in
                    if let sessionId = item.targetSessionId {
                        scene.openSessionFromUserAction(workspaceJid: item.id, sessionId: sessionId)
                    } else {
                        if item.isArchived { archivedExpanded = true }
                        if !scene.isWorkspaceExpanded(item.id) { scene.toggleWorkspaceExpanded(item.id) }
                    }
                }
            }
            if projection.showsFilter {
                Picker("筛选工作区", selection: $mode) {
                    ForEach(HCWorkspaceSidebarFilterMode.allCases, id: \.self) { filter in
                        Text(filter.label).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            if projection.groups.isEmpty && projection.archived.isEmpty {
                Text(query.isEmpty ? (mode == .active ? "暂无进行中或未读的工作区" : "暂无工作区") : "没有匹配的工作区")
                    .hcFont(.caption)
                    .foregroundStyle(.secondary)
                    .padding(8)
            }
            ForEach(projection.groups) { group in
                MacWorkspaceAgentSection(
                    group: group, projection: projection, prefs: prefs, query: query,
                    manualFilter: $manualFilter, actions: actions
                )
            }
            if !projection.archived.isEmpty {
                Section {
                    Button {
                        HCHaptics.light()
                        archivedExpanded.toggle()
                    } label: {
                        HStack {
                            Label(query.isEmpty ? "已归档（\(projection.archived.count)）" : "已归档中匹配 \(projection.archived.count) 个",
                                  systemImage: "archivebox")
                            Spacer()
                            Image(systemName: archivedExpanded ? "chevron.up" : "chevron.down")
                        }
                        .hcFont(.caption, weight: .semibold)
                        .foregroundStyle(.secondary)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if archivedExpanded {
                        ForEach(projection.archived) { workspace in
                            MacWorkspaceSection(
                                workspace: workspace, projection: projection, prefs: prefs, query: query, actions: actions
                            )
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
    }
}

private struct MacWorkspaceActions<SessionRow: View> {
    let onSetIcon: (WorkspaceGroup) -> Void
    let onRename: (WorkspaceGroup) -> Void
    let onDelete: (WorkspaceGroup) -> Void
    let sessionRow: (WorkspaceGroup, SessionInfo, Bool) -> SessionRow
}

private struct MacWorkspaceAgentSection<SessionRow: View>: View {
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    let group: HCWorkspaceAgentGroup
    let projection: WorkspaceSidebarProjection
    let prefs: WorkspaceSidebarPrefsStore?
    let query: String
    @Binding var manualFilter: Bool
    let actions: MacWorkspaceActions<SessionRow>

    var body: some View {
        let expanded = prefs?.isAgentExpandedAll(group.id) ?? true
        let slice = projection.slice(group, selected: scene.selectedWorkspaceJid, showAll: expanded)
        Section {
            ForEach(slice.visible) { workspace in
                MacWorkspaceSection(
                    workspace: workspace, projection: projection, prefs: prefs, query: query, actions: actions
                )
            }
            if slice.collapsibleCount > 0, let prefs {
                Button {
                    HCHaptics.light()
                    prefs.toggleAgentExpandedAll(group.id)
                } label: {
                    Label(expanded ? "收起" : "展开其余 \(slice.hiddenCount) 个",
                          systemImage: expanded ? "chevron.up.circle" : "chevron.down.circle")
                        .hcFont(.caption)
                        .foregroundStyle(palette.accent)
                }
                .buttonStyle(.plain)
            }
        } header: {
            HStack {
                Text(projection.agentNames[group.id] ?? group.title)
                    .hcFont(.meta, weight: .semibold)
                    .lineLimit(1)
                Spacer()
                if group.id == projection.groups.first?.id && (!projection.showsFilter || manualFilter) {
                    Button {
                        HCHaptics.selection()
                        manualFilter.toggle()
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                    }
                    .buttonStyle(.plain)
                    .help(manualFilter ? "收起筛选栏" : "筛选工作区")
                }
            }
        }
    }
}

private struct MacWorkspaceSection<SessionRow: View>: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let workspace: WorkspaceGroup
    let projection: WorkspaceSidebarProjection
    let prefs: WorkspaceSidebarPrefsStore?
    let query: String
    let actions: MacWorkspaceActions<SessionRow>

    var body: some View {
        let isProtectedHome = (workspace.isHome == true) || (workspace.isMyHome == true)
        let isSearching = !query.isEmpty
        let isExpanded = isSearching || scene.isWorkspaceExpanded(workspace.jid)
        let sessions = HCWorkspaceDirectoryLayout.matchedDirectorySessions(
            in: workspace, sessionsByWorkspace: store.sessionsByWorkspace, trimmedQuery: query,
            activeSessionsOnly: projection.activeSessionsOnly, isActive: projection.isActive,
            isWorkspaceMatchedByQuery: { projection.matchesWorkspaceHeader($0, query: query) },
            localHumanInteractionMs: projection.localSessionInteractionMs
        )
        let limit = isSearching ? sessions.count : store.visibleSessionLimit(for: workspace.jid)
        let items = HCWorkItemSidebarGroupPolicy.listItems(from: sessions)
        let visible = HCWorkItemSidebarGroupPolicy.visibleItems(items, conversationLimit: limit)
        let unloaded: Int = {
            if isSearching { return 0 }
            let serverUnloaded = store.unloadedSessionCount(in: workspace.jid)
            if projection.activeSessionsOnly {
                let missingActive = projection.unloadedActiveSessionCount(in: workspace.jid)
                return missingActive > 0 ? min(missingActive, serverUnloaded) : 0
            }
            return serverUnloaded
        }()
        let remaining = max(0, items.count - visible.count) + unloaded

        // Emit flat sibling rows inside the enclosing `List(selection:)` so every session row
        // keeps its own AppKit selection highlight and keyboard navigation focus.
        Group {
            HStack(spacing: 6) {
                Button {
                    HCHaptics.light()
                    withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                        scene.toggleWorkspaceExpanded(workspace.jid)
                    }
                } label: {
                    HStack(spacing: 8) {
                        WorkspaceSidebarIcon(
                            workspace: workspace, showsAgentAvatar: projection.avatarJids.contains(workspace.jid),
                            customIcon: prefs?.customIcon(for: workspace.jid)
                        )
                        Text(workspace.name)
                            .hcFont(.caption, weight: .semibold)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if workspace.isPinned && !isProtectedHome {
                            Image(systemName: "pin.fill")
                                .hcFont(.micro, weight: .regular)
                                .foregroundStyle(palette.accent)
                        }
                        Spacer(minLength: 4)
                        Text("\(sessions.count)")
                            .hcFont(.micro).monospacedDigit()
                            .foregroundStyle(.secondary)
                            .fixedSize()
                        Image(systemName: "chevron.right")
                            .hcFont(.micro, weight: .bold)
                            .foregroundStyle(.secondary)
                            .rotationEffect(.degrees(isExpanded ? 90 : 0))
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
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("在「\(workspace.name)」新建会话")
            }
            .padding(.vertical, 2)
            .contextMenu {
                if prefs != nil, workspace.readOnly != true {
                    Button("设置图标", systemImage: "face.smiling") { actions.onSetIcon(workspace) }
                }
                if let prefs, HCWorkspaceArchivePartition.canArchive(workspace) {
                    let archived = prefs.isArchived(workspace.jid)
                    Button(archived ? "取消归档" : "归档工作区", systemImage: archived ? "tray.and.arrow.up" : "archivebox") {
                        HCHaptics.light()
                        prefs.toggleArchived(workspace.jid)
                    }
                    Divider()
                }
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
                    actions.onRename(workspace)
                } label: {
                    Label("重命名工作区", systemImage: "pencil")
                }
                if !isProtectedHome {
                    Divider()
                    Button(role: .destructive) {
                        actions.onDelete(workspace)
                    } label: {
                        Label("删除工作区", systemImage: "trash")
                    }
                }
            }

            if isExpanded {
                ForEach(visible) { item in
                    switch item {
                    case let .session(session):
                        actions.sessionRow(workspace, session, projection.isRunningOrStopping(workspace.jid, session: session))
                    case let .workItems(group):
                        MacSidebarWorkItemGroupRows(
                            group: group,
                            activeSessionId: scene.selectedWorkspaceJid == workspace.jid ? scene.selectedSessionId : nil,
                            isSearching: isSearching,
                            runningOnly: projection.isFiltering && !isSearching,
                            isRunning: { projection.isRunningOrStopping(workspace.jid, session: $0) }
                        ) { session in
                            actions.sessionRow(workspace, session, projection.isRunningOrStopping(workspace.jid, session: session))
                        }
                    }
                }
                if remaining > 0 {
                    let fetchImmediately = projection.activeSessionsOnly && items.count <= visible.count && unloaded > 0
                    Button {
                        withAnimation(HCMotion.resolve(HCMotion.quick, reduceMotion: reduceMotion)) {
                            HCWorkspaceDirectoryLayout.performShowMore(
                                in: workspace.jid,
                                fetchServerPageImmediately: fetchImmediately,
                                store: store
                            )
                        }
                    } label: {
                        Text("展开更多（剩余 \(remaining) 条）")
                            .hcFont(.caption, weight: .medium)
                            .foregroundStyle(palette.accent)
                            .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

/// Emits grouped background-task sessions as flat sibling rows inside `List(selection:)` (no
/// enclosing `VStack`) so every child session retains independent native AppKit selection and
/// keyboard navigation via its `.tag(sessionKey)`.
private struct MacSidebarWorkItemGroupRows<SessionRow: View>: View {
    @State private var userExpanded: Bool?
    @State private var visibleLimit = HCWorkItemSidebarGroupPolicy.defaultExpandedLimit
    let group: HCWorkItemSidebarGroup
    let activeSessionId: String?
    let isSearching: Bool
    let runningOnly: Bool
    let isRunning: (SessionInfo) -> Bool
    let sessionRow: (SessionInfo) -> SessionRow

    var body: some View {
        let state = HCWorkItemSidebarGroupPolicy.displayState(
            for: group,
            activeSessionId: activeSessionId,
            isSearching: isSearching,
            runningOnly: runningOnly,
            userExpanded: userExpanded,
            visibleLimit: visibleLimit,
            isRunning: isRunning
        )
        Group {
            SidebarWorkItemGroupHeaderRow(
                totalCount: group.count,
                runningLabel: state.runningLabel,
                containsActive: state.containsActive,
                isExpanded: state.isExpanded,
                isForceExpanded: state.isForceExpanded,
                isCompactDesktop: true
            ) {
                userExpanded = !state.isExpanded
            }
            ForEach(state.visibleSessions) { session in
                sessionRow(session)
                    .padding(.leading, 12)
            }
            if state.isExpanded && state.hiddenCount > 0 {
                SidebarWorkItemGroupShowMoreRow(remaining: state.hiddenCount, isCompactDesktop: true) {
                    visibleLimit = state.nextVisibleLimit
                }
            }
        }
        .onChange(of: state.containsActive) { previous, active in
            userExpanded = HCWorkItemSidebarGroupPolicy.expansionAfterSelectionChange(
                userExpanded: userExpanded,
                previouslyActive: previous,
                containsActive: active
            )
        }
    }
}
#endif
