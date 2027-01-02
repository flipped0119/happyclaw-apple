import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

extension SessionsListContentView {
    private func workspaceDirectoryFlatRows(
        _ workspaces: [WorkspaceGroup], projection: WorkspaceSidebarProjection
    ) -> [HCWorkspaceDirectoryRow] {
        HCWorkspaceDirectoryLayout.rows(
            workspaces: workspaces,
            sessionsByWorkspace: store.sessionsByWorkspace,
            trimmedQuery: trimmedQuery,
            isLoadingSessions: store.isLoadingSessions,
            isWorkspaceExpanded: { scene.isWorkspaceExpanded($0) },
            visibleSessionLimit: { store.visibleSessionLimit(for: $0) },
            initialSessionsPerWorkspace: AppStore.initialSessionsPerWorkspace,
            unloadedSessionCount: { store.unloadedSessionCount(in: $0) },
            unloadedActiveSessionCount: { projection.unloadedActiveSessionCount(in: $0) },
            foldsIdleWhenCollapsed: usesCardFeed,
            activeSessionsOnly: projection.activeSessionsOnly, isActive: projection.isActive,
            // Live run state, not the list payload's status: header dot and fold agree.
            isRunning: projection.isRunningOrStopping,
            // Folding hides only idle sessions: anything that wants attention stays out.
            keepsVisibleWhenFolded: { wsJid, session in
                projection.isActive(wsJid, session: session)
                    || (scene.selectedWorkspaceJid == wsJid && scene.selectedSessionId == session.id)
            },
            isWorkspaceMatchedByQuery: { projection.matchesWorkspaceHeader($0, query: trimmedQuery) },
            groupWorkItems: true,
            // The workspace filter includes unread sessions, so only force disclosure.
            forceExpandWorkItems: directoryFilterMode == .active,
            activeSessionIdForWorkspace: { scene.selectedWorkspaceJid == $0 ? scene.selectedSessionId : nil },
            isWorkItemGroupExpanded: { workItemGroupExpandedByWorkspace[$0] },
            workItemVisibleLimit: { workItemGroupLimitByWorkspace[$0] ?? HCWorkItemSidebarGroupPolicy.defaultExpandedLimit },
            localHumanInteractionMs: projection.localSessionInteractionMs
        )
    }

    var directoryConnectionStatus: some View {
        HStack(spacing: 4) {
            Circle()
                .fill(store.wsConnected ? palette.success : palette.warning)
                .frame(width: 6, height: 6)
            Text(store.wsConnected ? "已连接" : "重连中")
                .font(.caption2)
                .foregroundStyle(store.wsConnected ? palette.success : palette.textMuted)
        }
    }

    @ViewBuilder
    var workspaceDirectorySections: some View {
        let projection = WorkspaceSidebarProjection(
            store: store, account: scene.accountSession, mode: directoryFilterMode,
            query: trimmedQuery, manualOpen: directoryFilterBarManualOpen
        )
        if trimmedQuery.isEmpty {
            WorkspaceAttentionSectionView(result: projection.attention, avatarJids: projection.avatarJids, prefs: workspaceSidebarPrefs) { item in
                if let sessionId = item.targetSessionId {
                    openSession(workspaceJid: item.id, sessionId: sessionId)
                } else {
                    if item.isArchived { archivedSectionExpanded = true }
                    if !scene.isWorkspaceExpanded(item.id) { scene.toggleWorkspaceExpanded(item.id) }
                }
            }
            .listRowSeparator(isSidebarColumn ? .hidden : .automatic)
            .listRowBackground(directoryRowBackground)
        }
        if projection.showsFilter && !isSidebarColumn {
            @Bindable var bindableUIState = uiState
            Section {
                Picker("筛选工作区", selection: $bindableUIState.directoryFilterMode) {
                    ForEach(HCWorkspaceSidebarFilterMode.allCases, id: \.self) { mode in
                        Text(mode.label).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(
                    top: 4,
                    leading: sidebarStyle.filterBarHorizontalInset,
                    bottom: 4,
                    trailing: sidebarStyle.isSidebarColumn ? 16 : 0
                ))
                .listRowSeparator(isSidebarColumn ? .hidden : .automatic)
            }
        }
        if projection.groups.isEmpty && projection.archived.isEmpty {
            directoryEmptySection
        }
        ForEach(projection.groups) { group in
            directoryAgentSection(group, projection: projection)
        }
        if let workspaceSidebarPrefs, !projection.archived.isEmpty {
            @Bindable var bindableUIState = uiState
            WorkspaceArchivedSectionView(
                workspaces: projection.archived, avatarJids: projection.avatarJids, isSearching: !trimmedQuery.isEmpty,
                expanded: $bindableUIState.archivedSectionExpanded, prefs: workspaceSidebarPrefs,
                isWorkspaceExpanded: { scene.isWorkspaceExpanded($0) },
                toggleWorkspace: { scene.toggleWorkspaceExpanded($0) },
                onSetIcon: { workspaceForIconPicker = $0 }
            ) { workspace in
                ForEach(workspaceDirectoryFlatRows([workspace], projection: projection).dropFirst()) { row in
                    workspaceDirectoryRowView(row, avatarJids: projection.avatarJids)
                }
            }
            .listRowSeparator(isSidebarColumn ? .hidden : .automatic)
            .listRowBackground(directoryRowBackground)
        }
    }

    @ViewBuilder
    private func directoryAgentSection(_ group: HCWorkspaceAgentGroup, projection: WorkspaceSidebarProjection) -> some View {
        let expanded = workspaceSidebarPrefs?.isAgentExpandedAll(group.id) ?? true
        let slice = projection.slice(group, selected: scene.selectedWorkspaceJid, showAll: expanded)
        let rows = workspaceDirectoryFlatRows(slice.visible, projection: projection)
        if usesCardFeed && !isSidebarColumn {
            // Keep the workspace header and session rows separate so swipe actions stay scoped.
            ForEach(HCWorkspaceDirectoryLayout.groups(rows)) { card in
                Section {
                    ForEach(card.rows) { row in workspaceDirectoryRowView(row, avatarJids: projection.avatarJids) }
                } header: {
                    VStack(alignment: .leading, spacing: 8) {
                        if card.id == rows.first?.id {
                            directoryAgentHeading(group, projection: projection)
                        }
                        workspaceDirectoryRowView(card.header, avatarJids: projection.avatarJids)
                    }
                    .textCase(nil)
                }
            }
        } else if usesCardFeed {
            // Sidebar `.listStyle(.sidebar)`: avoid `Section(..., header:)` so iOS never injects
            // duplicate system disclosure chevrons beside our custom workspace fold rows.
            Section {
                directoryAgentHeading(group, projection: projection)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                ForEach(rows) { row in workspaceDirectoryRowView(row, avatarJids: projection.avatarJids) }
            }
        } else {
            Section {
                ForEach(rows) { row in workspaceDirectoryRowView(row, avatarJids: projection.avatarJids) }
            } header: {
                directoryAgentHeading(group, projection: projection)
            }
        }
        if slice.collapsibleCount > 0, let workspaceSidebarPrefs {
            Button {
                HCHaptics.light()
                workspaceSidebarPrefs.toggleAgentExpandedAll(group.id)
            } label: {
                Label(expanded ? "收起" : "展开其余 \(slice.hiddenCount) 个",
                      systemImage: expanded ? "chevron.up.circle" : "chevron.down.circle")
                    .hcFont(.meta)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            }
            .listRowBackground(directoryRowBackground)
            .listRowSeparator(isSidebarColumn ? .hidden : .automatic)
        }
    }

    private func directoryAgentHeading(_ group: HCWorkspaceAgentGroup, projection: WorkspaceSidebarProjection) -> some View {
        HStack(spacing: 6) {
            if projection.groups.count > 1 || !group.isPrimary {
                Text(projection.agentNames[group.id] ?? group.title).lineLimit(1)
            } else if !usesCardFeed {
                Text("工作区与会话")
            }
            Spacer()
            if group.id == projection.groups.first?.id {
                directoryConnectionStatus
                if !projection.showsFilter || directoryFilterBarManualOpen {
                    Button {
                        directoryFilterBarManualOpen.toggle()
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(directoryFilterBarManualOpen ? "收起筛选栏" : "筛选工作区")
                }
            }
        }
        .textCase(nil)
    }

    private var directoryEmptySection: some View {
        Section {
            if !trimmedQuery.isEmpty {
                ContentUnavailableView.search(text: searchText)
            } else if directoryFilterMode == .active {
                ContentUnavailableView("暂无进行中或未读的工作区", systemImage: "checkmark.circle")
            } else {
                ContentUnavailableView(
                    "暂无工作区",
                    systemImage: "bubble.left.and.text.bubble.right",
                    description: Text("点击右上角新建工作区，立即开始与 HappyClaw 对话。")
                )
            }
        }
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private var directoryActionHandlers: HCDirectoryRowActionHandlers {
        HCDirectoryRowActionHandlers(
            accentColor: palette.accent,
            newSessionSymbol: "square.and.pencil",
            onWorkspaceSettings: { settingsWorkspace = $0 },
            onSetWorkspaceIcon: { workspaceForIconPicker = $0 },
            onToggleArchiveWorkspace: { workspace in
                HCHaptics.light()
                workspaceSidebarPrefs?.toggleArchived(workspace.jid)
            },
            isWorkspaceArchived: { workspaceSidebarPrefs?.isArchived($0) == true },
            onBrowseFiles: { workspaceForFiles = $0 },
            onTogglePinWorkspace: { workspace in
                HCHaptics.medium()
                Task { await store.togglePinWorkspace(workspace) }
            },
            onNewSession: { workspace in
                scene.newSessionWorkspaceJid = workspace.jid
            },
            onRenameWorkspace: { workspace in
                workspaceRenameDraft = workspace.name
                workspacePendingRename = workspace
            },
            onBindProfile: { workspace in
                scene.profileBindingWorkspaceJid = workspace.jid
            },
            onBindWorkspaceIm: { workspace in
                scene.imBindingTarget = .workspace(workspaceJid: workspace.jid, workspaceName: workspace.name)
            },
            onDeleteWorkspace: { workspace in
                workspacePendingDelete = workspace
            },
            isSessionRunning: { workspaceJid, session in
                store.isSessionRunning(workspaceJid: workspaceJid, sessionId: session.id)
            },
            isSessionStopping: { workspaceJid, session in
                store.isSessionStopping(workspaceJid: workspaceJid, sessionId: session.id)
            },
            onInterruptSession: { workspaceJid, session in
                HCHaptics.medium()
                Task { _ = await store.interruptSession(workspaceJid: workspaceJid, sessionId: session.id) }
            },
            onTogglePinSession: { workspaceJid, session in
                HCHaptics.medium()
                let prefs = workspaceSidebarPrefs
                Task {
                    await SidebarCustomGroupCoordinator.togglePinSession(
                        workspaceJid: workspaceJid,
                        session: session,
                        store: store,
                        prefs: prefs
                    )
                }
            },
            onRenameSession: { workspaceJid, session in
                sessionRenameDraft = session.name
                sessionPendingRename = (workspaceJid, session)
            },
            onBindSessionIm: { workspaceJid, session in
                scene.imBindingTarget = .session(workspaceJid: workspaceJid, sessionId: session.id, sessionName: session.name)
            },
            onDeleteSession: { workspaceJid, session in
                requestDeleteSession(workspaceJid: workspaceJid, session: session)
            }
        )
    }

    private func workspaceDirectoryRowView(_ row: HCWorkspaceDirectoryRow, avatarJids: Set<String>) -> some View {
        let isSelectedSession: Bool = {
            if case let .session(workspace, session) = row.swipeScope {
                return scene.selectedWorkspaceJid == workspace.jid && scene.selectedSessionId == session.id
            }
            return false
        }()
        // Wrap the `switch row.kind` inside a concrete `HStack` and apply row background + actions
        // uniformly outside so SwiftUI `List` sees a single fixed row type and stays lazy (PM-541).
        return HStack(spacing: 0) {
            workspaceDirectoryRowContent(row, avatarJids: avatarJids)
        }
        .listRowSeparator(isSidebarColumn ? .hidden : .automatic)
        .listRowBackground(directoryRowBackgroundView(isSelected: isSelectedSession))
        .hcDirectoryRowActions(for: row.swipeScope, handlers: directoryActionHandlers)
    }

    @ViewBuilder
    private func directoryRowBackgroundView(isSelected: Bool) -> some View {
        if isSidebarColumn {
            if isSelected {
                RoundedRectangle(
                    cornerRadius: SessionFeedListRowStyle.sidebarSelectionCornerRadius,
                    style: .continuous
                )
                .fill(SessionFeedListRowStyle.sidebarSelectionFill(isDark: palette.isDark))
                .padding(.horizontal, SessionFeedListRowStyle.sidebarSelectionHorizontalInset)
                .padding(.vertical, 1)
            } else {
                Color.clear
            }
        } else if directoryRowBackground != nil || isSelected {
            ZStack {
                directoryRowBackground
                if isSelected { palette.accentSoft.opacity(0.45) }
            }
        }
    }

    @ViewBuilder
    private func workspaceDirectoryRowContent(_ row: HCWorkspaceDirectoryRow, avatarJids: Set<String>) -> some View {
        switch row.kind {
        case let .workspaceHeader(workspace, isProtectedHome, totalSessionCount, hasRunning, isExpanded, isSearching):
            workspaceDirectoryHeaderRow(
                workspace: workspace,
                showsAgentAvatar: avatarJids.contains(workspace.jid), isProtectedHome: isProtectedHome,
                totalSessionCount: totalSessionCount,
                hasRunning: hasRunning,
                isExpanded: isExpanded,
                isSearching: isSearching
            )
        case .loading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在加载会话…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, directoryChildIndent)
        case let .emptyPrompt(workspace):
            emptyWorkspaceSessionPrompt(workspace: workspace)
                .padding(.leading, directoryChildIndent)
        case let .workItemGroupHeader(workspace, total, _, label, active, expanded, forced):
            SidebarWorkItemGroupHeaderRow(
                totalCount: total, runningLabel: label, containsActive: active,
                isExpanded: expanded, isForceExpanded: forced, isCompactDesktop: !usesCardFeed
            ) {
                workItemGroupExpandedByWorkspace[workspace.jid] = !expanded
            }
            .padding(.leading, directoryChildIndent)
        case let .workItemGroupShowMore(jid, remaining):
            SidebarWorkItemGroupShowMoreRow(remaining: remaining, isCompactDesktop: !usesCardFeed) {
                workItemGroupLimitByWorkspace[jid] = row.nextWorkItemLimit
            }
            .padding(.leading, directoryChildIndent)
        case let .workItemSession(workspace, session):
            let selected = scene.selectedWorkspaceJid == workspace.jid && scene.selectedSessionId == session.id
            sessionRow(workspace: workspace, session: session, isSelected: selected)
                .padding(.leading, directoryChildIndent + 12)
        case let .session(workspace, session):
            let isSelected = scene.selectedWorkspaceJid == workspace.jid
                && scene.selectedSessionId == session.id
            sessionRow(workspace: workspace, session: session, isSelected: isSelected)
                .padding(.leading, directoryChildIndent)
        case let .showMore(workspaceJid, remaining):
            Button {
                withAnimation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion)) {
                    HCWorkspaceDirectoryLayout.performShowMore(
                        in: workspaceJid,
                        fetchServerPageImmediately: row.fetchServerPageImmediately,
                        store: store
                    )
                }
            } label: {
                Label("展开更多会话（剩余 \(remaining) 条）", systemImage: "chevron.down.circle")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.accent)
            }
            .padding(.leading, directoryChildIndent)
        case let .idleFold(workspaceJid, count, includesUnloaded):
            Button {
                HCHaptics.light()
                withAnimation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion)) {
                    scene.toggleWorkspaceExpanded(workspaceJid)
                }
            } label: {
                HStack(spacing: 6) {
                    Text(includesUnloaded ? "还有 \(count) 个会话" : "还有 \(count) 个空闲")
                        .font(.subheadline)
                        .foregroundStyle(palette.textSecondary)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textMuted)
                        .frame(width: 44, height: 44)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("dir-ws-idle-\(workspaceJid)")
            .accessibilityHint("轻点展开工作区")
        case let .collapse(workspaceJid, initialLimit):
            Button {
                withAnimation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion)) {
                    store.collapseSessionsPage(in: workspaceJid)
                }
            } label: {
                Label("收起至前 \(initialLimit) 条", systemImage: "chevron.up.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, directoryChildIndent)
        }
    }

    private func workspaceDirectoryHeaderRow(
        workspace: WorkspaceGroup,
        showsAgentAvatar: Bool,
        isProtectedHome: Bool,
        totalSessionCount: Int,
        hasRunning: Bool,
        isExpanded: Bool,
        isSearching: Bool
    ) -> some View {
        HStack(spacing: 8) {
            Button {
                guard !isSearching else { return }
                HCHaptics.light()
                withAnimation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion)) {
                    scene.toggleWorkspaceExpanded(workspace.jid)
                }
            } label: {
                HStack(spacing: 8) {
                    WorkspaceSidebarIcon(
                        workspace: workspace, showsAgentAvatar: showsAgentAvatar,
                        customIcon: workspaceSidebarPrefs?.customIcon(for: workspace.jid)
                    )
                    Text(workspace.name)
                        .font(usesCardFeed ? .footnote.weight(.semibold) : .subheadline.weight(.semibold))
                        .foregroundStyle(usesCardFeed ? palette.textSecondary : palette.textPrimary)
                        .lineLimit(1)
                    if isProtectedHome {
                        Text("主空间")
                            .hcScaledFont(size: 10, weight: .semibold)
                            .foregroundStyle(isSidebarColumn ? palette.textSecondary : palette.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                Capsule().fill(
                                    isSidebarColumn
                                        ? (palette.isDark ? Color.white.opacity(0.10) : Color.black.opacity(0.06))
                                        : palette.accentSoft
                                )
                            )
                    } else if workspace.isPinned {
                        Image(systemName: "pin.fill")
                            .hcScaledFont(size: 10, weight: .semibold)
                            .foregroundStyle(palette.textMuted)
                            .hcSymbolBounce(value: workspace.isPinned)
                    }
                    Spacer(minLength: 4)
                    if hasRunning {
                        Circle()
                            .fill(isSidebarColumn ? palette.textSecondary : palette.status(.running))
                            .frame(width: 6, height: 6)
                            .accessibilityLabel("运行中")
                    }
                    if store.isLoadingSessions && totalSessionCount == 0 {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text("\(totalSessionCount)")
                            .hcFont(.caption).monospacedDigit()
                            .fixedSize()
                            .foregroundStyle(palette.textSecondary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("dir-ws-\(workspace.jid)")
            .accessibilityAddTraits(usesCardFeed ? [.isButton, .isHeader] : .isButton)
            .accessibilityLabel("\(workspace.name)，\(totalSessionCount) 个会话")
            .accessibilityValue(isExpanded ? "已展开" : "已折叠")
            .accessibilityHint(isSearching ? "搜索结果已自动展开" : (isExpanded ? "轻点折叠工作区" : "轻点展开工作区"))

            Menu {
                let scope = HCWorkspaceDirectorySwipeScope.workspace(workspace: workspace, canDeleteAndPin: !isProtectedHome)
                let handlers = directoryActionHandlers
                ForEach(scope.resolvedActions(handlers: handlers).contextMenu) { item in
                    if item.followsDivider { Divider() }
                    Button(role: item.isDestructive ? .destructive : nil) {
                        handlers.invoke(item.id, for: scope)
                    } label: {
                        Label(item.title, systemImage: item.systemImage)
                    }
                    .disabled(item.isDisabled)
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .accessibilityLabel("工作区 \(workspace.name) 更多操作")
            .accessibilityIdentifier("dir-ws-menu-\(workspace.jid)")
        }
    }

    private func emptyWorkspaceSessionPrompt(workspace: WorkspaceGroup) -> some View {
        Button {
            HCHaptics.light()
            scene.newSessionWorkspaceJid = workspace.jid
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "plus.bubble")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.accent)
                    .frame(width: 18)
                    .accessibilityHidden(true)
                Text("点击发起新对话")
                    .font(.subheadline)
                    .foregroundStyle(palette.accent)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .opacity(store.isCreatingSession ? 0.45 : 1)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(store.isCreatingSession)
    }

    func openSession(workspaceJid: String, sessionId: String) {
        if let onOpenCompactSession {
            onOpenCompactSession(workspaceJid, sessionId)
        } else {
            preferredCompactColumn = .detail
            scene.openSessionFromUserAction(
                workspaceJid: workspaceJid,
                sessionId: sessionId,
                switchToChat: true
            )
        }
    }

    private func sessionRow(workspace: WorkspaceGroup, session: SessionInfo, isSelected: Bool) -> some View {
        let draft = store.draftText(for: workspace.jid, sessionId: session.id)
        let sessionRunning = store.isSessionRunning(workspaceJid: workspace.jid, sessionId: session.id)
        let sessionStopping = store.isSessionStopping(workspaceJid: workspace.jid, sessionId: session.id)
        return HStack(spacing: 0) {
            Button {
                HCHaptics.light()
                openSession(workspaceJid: workspace.jid, sessionId: session.id)
            } label: {
            HStack(spacing: 10) {
                Image(systemName: session.isPinned ? "pin.fill" : (isSelected ? "bubble.left.fill" : "bubble.left"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(session.isPinned ? palette.textMuted : (isSelected ? palette.textPrimary : palette.textSecondary))
                    .frame(width: 18)
                    .hcSymbolReplace()
                    .hcSymbolBounce(value: session.isPinned)

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 5) {
                        Text(session.name)
                            .font(.subheadline.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                        HCLinkedImBadge(groups: session.linkedImGroups)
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

                Spacer(minLength: 4)

                if let rel = HCRelativeTimeFormatter.string(from: session.lastActiveAt ?? session.createdAt) {
                    Text(rel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }

                if sessionStopping {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("正在停止")
                } else if sessionRunning {
                    Circle()
                        .fill(palette.status(.running))
                        .frame(width: 7, height: 7)
                        .accessibilityLabel("运行中")
                } else if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("dir-session-\(workspace.jid)-\(session.id)")
        .hcSessionRowPressPrefetch {
            scene.prefetchSessionOnPress(workspaceJid: workspace.jid, sessionId: session.id)
        }

        Menu {
            if sessionRunning || sessionStopping {
                Button(sessionStopping ? "正在停止…" : "中断当前生成") {
                    HCHaptics.medium()
                    Task { _ = await store.interruptSession(workspaceJid: workspace.jid, sessionId: session.id) }
                }
                .disabled(sessionStopping)
                Divider()
            }
            Button(session.isPinned ? "取消置顶" : "置顶") {
                let prefs = workspaceSidebarPrefs
                Task {
                    await SidebarCustomGroupCoordinator.togglePinSession(
                        workspaceJid: workspace.jid,
                        session: session,
                        store: store,
                        prefs: prefs
                    )
                }
            }
            Button("重命名") { sessionRenameDraft = session.name; sessionPendingRename = (workspace.jid, session) }
            if let prefs = workspaceSidebarPrefs {
                let runtimeKey = SessionAddress.runtimeJid(workspaceJid: workspace.jid, sessionId: session.id)
                let isArchived = prefs.isSessionArchived(runtimeKey)
                Button(isArchived ? "取消归档" : "归档") {
                    HCHaptics.selection()
                    prefs.setSessionArchived(!isArchived, for: runtimeKey)
                    store.showToast(isArchived ? "已取消归档「\(session.name)」" : "已归档会话「\(session.name)」")
                }
            }
            if workspace.readOnly != true, session.isImBindable {
                Button("飞书 / IM 绑定") {
                    scene.imBindingTarget = .session(workspaceJid: workspace.jid, sessionId: session.id, sessionName: session.name)
                }
            }
            Button("删除", role: .destructive) { requestDeleteSession(workspaceJid: workspace.jid, session: session) }
        } label: {
            Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("会话 \(session.name) 更多操作")
        }
    }
}
