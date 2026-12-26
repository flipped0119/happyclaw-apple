import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

extension SessionsListContentView {
    private var workspaceDirectoryFlatRows: [HCWorkspaceDirectoryRow] {
        HCWorkspaceDirectoryLayout.rows(
            workspaces: filteredWorkspaces,
            sessionsByWorkspace: store.sessionsByWorkspace,
            trimmedQuery: trimmedQuery,
            isLoadingSessions: store.isLoadingSessions,
            isWorkspaceExpanded: { scene.isWorkspaceExpanded($0) },
            visibleSessionLimit: { store.visibleSessionLimit(for: $0) },
            initialSessionsPerWorkspace: AppStore.initialSessionsPerWorkspace,
            unloadedSessionCount: { store.unloadedSessionCount(in: $0) },
            foldsIdleWhenCollapsed: usesCardFeed,
            // Live run state, not the list payload's status: header dot and fold agree.
            isRunning: { wsJid, session in
                store.isSessionRunning(workspaceJid: wsJid, sessionId: session.id)
                    || store.isSessionStopping(workspaceJid: wsJid, sessionId: session.id)
            },
            // Folding hides only idle sessions: anything that wants attention stays out.
            keepsVisibleWhenFolded: { wsJid, session in
                if scene.selectedWorkspaceJid == wsJid && scene.selectedSessionId == session.id { return true }
                if session.status == "error" { return true }
                let key = SessionAddress.runtimeJid(workspaceJid: wsJid, sessionId: session.id)
                let shared = store.sharedData
                return shared.waitingQuestionSessionKeys.contains(key)
                    || shared.workItemsStore.waitingAnswerKeys.contains(key)
                    || shared.systemRunFailures[key] == true
                    || shared.usageLimitWaits[key] != nil
                    || shared.systemUnreadCompletedAt[key] != nil
            }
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

    /// Classic collapsible workspace-tree directory mode (1-tap toggleable from the top toolbar).
    /// Renders workspace headers and expanded sessions as sibling `List` rows (rather than nesting
    /// child rows inside a `DisclosureGroup` with `.swipeActions`), so SwiftUI never merges workspace
    /// swipe actions onto child session rows.
    @ViewBuilder
    var workspaceDirectorySections: some View {
        if filteredWorkspaces.isEmpty {
            Section {
                if !trimmedQuery.isEmpty {
                    ContentUnavailableView.search(text: searchText)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                } else {
                    ContentUnavailableView(
                        "暂无工作区",
                        systemImage: "bubble.left.and.text.bubble.right",
                        description: Text("点击右上角新建工作区，立即开始与 HappyClaw 对话。")
                    )
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                }
            }
        } else if usesCardFeed {
            // One inset card per workspace, its header as plain text above the card.
            let groups = HCWorkspaceDirectoryLayout.groups(workspaceDirectoryFlatRows)
            let firstGroupId = groups.first?.id
            ForEach(groups) { group in
                Section {
                    ForEach(group.rows) { row in
                        workspaceDirectoryRowView(row)
                    }
                } header: {
                    VStack(alignment: .leading, spacing: 8) {
                        if group.id == firstGroupId { directoryConnectionStatus }
                        workspaceDirectoryRowView(group.header)
                    }
                    .textCase(nil)
                }
            }
        } else {
            Section {
                ForEach(workspaceDirectoryFlatRows) { row in
                    workspaceDirectoryRowView(row)
                }
            } header: {
                HStack(spacing: 6) {
                    Text("工作区与会话")
                    Spacer()
                    directoryConnectionStatus
                }
                .listRowBackground(directoryRowBackground)
            }
        }
    }

    private var directoryActionHandlers: HCDirectoryRowActionHandlers {
        HCDirectoryRowActionHandlers(
            accentColor: palette.accent,
            newSessionSymbol: "square.and.pencil",
            onWorkspaceSettings: { settingsWorkspace = $0 },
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
                Task { await store.togglePinSession(workspaceJid: workspaceJid, session: session) }
            },
            onRenameSession: { workspaceJid, session in
                sessionRenameDraft = session.name
                sessionPendingRename = (workspaceJid, session)
            },
            onBindSessionIm: { workspaceJid, session in
                scene.imBindingTarget = .session(workspaceJid: workspaceJid, sessionId: session.id, sessionName: session.name)
            },
            onDeleteSession: { workspaceJid, session in
                sessionPendingDelete = (workspaceJid, session)
            }
        )
    }

    private func workspaceDirectoryRowView(_ row: HCWorkspaceDirectoryRow) -> some View {
        let isSelectedSession: Bool = {
            if case let .session(workspace, session) = row.kind {
                return scene.selectedWorkspaceJid == workspace.jid && scene.selectedSessionId == session.id
            }
            return false
        }()
        // Wrap the `switch row.kind` inside a concrete `HStack` and apply row background + actions
        // uniformly outside so SwiftUI `List` sees a single fixed row type and stays lazy (PM-541).
        return HStack(spacing: 0) {
            workspaceDirectoryRowContent(row)
        }
        .listRowBackground(
            directoryRowBackground == nil && !isSelectedSession
                ? nil
                : ZStack {
                    directoryRowBackground
                    if isSelectedSession { palette.accentSoft.opacity(0.45) }
                }
        )
        .hcDirectoryRowActions(for: row.swipeScope, handlers: directoryActionHandlers)
    }

    @ViewBuilder
    private func workspaceDirectoryRowContent(_ row: HCWorkspaceDirectoryRow) -> some View {
        switch row.kind {
        case let .workspaceHeader(workspace, isProtectedHome, totalSessionCount, hasRunning, isExpanded, isSearching):
            workspaceDirectoryHeaderRow(
                workspace: workspace,
                isProtectedHome: isProtectedHome,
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
        case let .session(workspace, session):
            let isSelected = scene.selectedWorkspaceJid == workspace.jid
                && scene.selectedSessionId == session.id
            sessionRow(workspace: workspace, session: session, isSelected: isSelected)
                .padding(.leading, directoryChildIndent)
        case let .showMore(workspaceJid, remaining):
            Button {
                withAnimation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion)) {
                    store.showMoreSessions(in: workspaceJid)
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
                    if let emoji = workspace.agentProfileAvatarEmoji, !emoji.isEmpty {
                        Text(emoji)
                            .font(.subheadline)
                    } else {
                        HCBrandMark(size: 18)
                    }
                    Text(workspace.name)
                        .font(usesCardFeed ? .footnote.weight(.semibold) : .subheadline.weight(.semibold))
                        .foregroundStyle(usesCardFeed ? palette.textSecondary : palette.textPrimary)
                        .lineLimit(1)
                    if isProtectedHome {
                        Text("主空间")
                            .hcScaledFont(size: 10, weight: .semibold)
                            .foregroundStyle(palette.accent)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(palette.accentSoft))
                    } else if workspace.isPinned {
                        Image(systemName: "pin.fill")
                            .hcScaledFont(size: 10, weight: .semibold)
                            .foregroundStyle(.orange)
                            .hcSymbolBounce(value: workspace.isPinned)
                    }
                    Spacer(minLength: 4)
                    if hasRunning {
                        Circle()
                            .fill(palette.status(.running))
                            .frame(width: 6, height: 6)
                            .accessibilityLabel("运行中")
                    }
                    if store.isLoadingSessions && totalSessionCount == 0 {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text("\(totalSessionCount)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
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
                if !isProtectedHome {
                    Button {
                        HCHaptics.medium()
                        Task { await store.togglePinWorkspace(workspace) }
                    } label: {
                        Label(
                            workspace.isPinned ? "取消置顶工作区" : "置顶工作区",
                            systemImage: workspace.isPinned ? "pin.slash" : "pin"
                        )
                    }
                }
                Button("工作区设置", systemImage: "gearshape") {
                    settingsWorkspace = workspace
                }
                Button("浏览工作区文件与目录", systemImage: "folder") {
                    workspaceForFiles = workspace
                }
                Button {
                    scene.newSessionWorkspaceJid = workspace.jid
                } label: {
                    Label("新建会话", systemImage: "square.and.pencil")
                }
                Button {
                    workspaceRenameDraft = workspace.name
                    workspacePendingRename = workspace
                } label: {
                    Label("重命名工作区", systemImage: "pencil")
                }
                if workspace.readOnly != true {
                    Button("绑定智能体档案", systemImage: "person.crop.square") { scene.profileBindingWorkspaceJid = workspace.jid }
                    Button("绑定飞书 / IM 话题群", systemImage: "paperplane") {
                        scene.imBindingTarget = .workspace(workspaceJid: workspace.jid, workspaceName: workspace.name)
                    }
                }
                if !isProtectedHome {
                    Divider()
                    Button(role: .destructive) {
                        workspacePendingDelete = workspace
                    } label: {
                        Label("删除工作区", systemImage: "trash")
                    }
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
            scene.openSessionFromUserAction(workspaceJid: workspaceJid, sessionId: sessionId)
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
                    .foregroundStyle(session.isPinned ? .orange : (isSelected ? palette.accent : .secondary))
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
                Task { await store.togglePinSession(workspaceJid: workspace.jid, session: session) }
            }
            Button("重命名") { sessionRenameDraft = session.name; sessionPendingRename = (workspace.jid, session) }
            if workspace.readOnly != true, session.isImBindable {
                Button("飞书 / IM 绑定") {
                    scene.imBindingTarget = .session(workspaceJid: workspace.jid, sessionId: session.id, sessionName: session.name)
                }
            }
            Button("删除", role: .destructive) { sessionPendingDelete = (workspace.jid, session) }
        } label: {
            Image(systemName: "ellipsis").frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel("会话 \(session.name) 更多操作")
        }
    }
}
