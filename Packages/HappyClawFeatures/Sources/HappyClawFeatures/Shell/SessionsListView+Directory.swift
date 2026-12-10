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
            unloadedSessionCount: { store.unloadedSessionCount(in: $0) }
        )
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
        } else {
            Section {
                ForEach(workspaceDirectoryFlatRows) { row in
                    workspaceDirectoryRowView(row)
                }
            } header: {
                HStack(spacing: 6) {
                    Text("工作区与会话")
                    Spacer()
                    HStack(spacing: 4) {
                        Circle()
                            .fill(store.wsConnected ? palette.success : palette.warning)
                            .frame(width: 6, height: 6)
                        Text(store.wsConnected ? "实时在线" : "重连中")
                            .font(.caption2)
                            .foregroundStyle(store.wsConnected ? palette.success : palette.textMuted)
                    }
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
        workspaceDirectoryRowContent(row)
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
            .listRowBackground(directoryRowBackground)
        case .loading:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("正在加载会话…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.leading, 12)
            .listRowBackground(directoryRowBackground)
        case let .emptyPrompt(workspace):
            emptyWorkspaceSessionPrompt(workspace: workspace)
                .padding(.leading, 12)
                .listRowBackground(directoryRowBackground)
        case let .session(workspace, session):
            let isSelected = scene.selectedWorkspaceJid == workspace.jid
                && scene.selectedSessionId == session.id
            sessionRow(workspace: workspace, session: session, isSelected: isSelected)
                .padding(.leading, 12)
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
            .padding(.leading, 12)
            .listRowBackground(directoryRowBackground)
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
            .padding(.leading, 12)
            .listRowBackground(directoryRowBackground)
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
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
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
                            .fill(palette.success)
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
            .accessibilityAddTraits(.isButton)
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
            scene.newSessionWorkspaceJid = workspace.jid
        } label: {
            Label("点击发起新对话", systemImage: "plus.bubble")
                .font(.subheadline)
                .foregroundStyle(palette.accent)
        }
        .disabled(store.isCreatingSession)
    }

    private func workspaceSectionHeader(
        workspace: WorkspaceGroup,
        isProtectedHome: Bool,
        sessionCount: Int,
        hasRunning: Bool,
        isExpanded: Bool
    ) -> some View {
        HStack(spacing: 8) {
            Button {
                withAnimation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion)) {
                    scene.toggleWorkspaceExpanded(workspace.jid)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)

                    if let emoji = workspace.agentProfileAvatarEmoji, !emoji.isEmpty {
                        Text(emoji)
                            .font(.subheadline)
                    } else {
                        HCBrandMark(size: 16)
                    }

                    Text(workspace.name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)

                    Text("\(sessionCount)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)

                    if hasRunning {
                        Circle()
                            .fill(palette.success)
                            .frame(width: 6, height: 6)
                        .accessibilityLabel("运行中")
                    }

                    if isProtectedHome {
                        Text("主空间")
                            .hcScaledFont(size: 10, weight: .semibold)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.secondary.opacity(0.14)))
                    }
                    Spacer(minLength: 4)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                scene.newSessionWorkspaceJid = workspace.jid
            } label: {
                Image(systemName: "plus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.accent)
            }
            .buttonStyle(.plain)
            .disabled(store.isCreatingSession)
            .accessibilityLabel("在 \(workspace.name) 新建会话")

            Menu {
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

                if !isProtectedHome {
                    Divider()
                    Button(role: .destructive) {
                        workspacePendingDelete = workspace
                    } label: {
                        Label("删除工作区", systemImage: "trash")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel("工作区 \(workspace.name) 更多操作")
        }
        .textCase(nil)
    }

    func openSession(workspaceJid: String, sessionId: String) {
        if let onOpenCompactSession {
            if HCInteractionTimingPolicy.shouldBeginSessionOpen(
                currentWorkspaceJid: scene.selectedWorkspaceJid,
                currentSessionId: scene.selectedSessionId,
                targetWorkspaceJid: workspaceJid,
                targetSessionId: sessionId,
                pushesCompactNavigationDetail: true
            ) {
                HCInteractionTiming.begin(.sessionOpen, scope: scene.timingScope)
            }
            onOpenCompactSession(workspaceJid, sessionId)
        } else {
            preferredCompactColumn = .detail
            scene.openSessionFromUserAction(workspaceJid: workspaceJid, sessionId: sessionId)
        }
    }

    private func sessionRow(workspace: WorkspaceGroup, session: SessionInfo, isSelected: Bool) -> some View {
        let draft = store.draftText(for: workspace.jid, sessionId: session.id)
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

                let sessionRunning = store.isSessionRunning(workspaceJid: workspace.jid, sessionId: session.id)
                let sessionStopping = store.isSessionStopping(workspaceJid: workspace.jid, sessionId: session.id)
                if sessionStopping {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("正在停止")
                } else if sessionRunning {
                    Circle()
                        .fill(palette.success)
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

        Menu {
            if store.isSessionRunning(workspaceJid: workspace.jid, sessionId: session.id) || store.isSessionStopping(workspaceJid: workspace.jid, sessionId: session.id) {
                Button(store.isSessionStopping(workspaceJid: workspace.jid, sessionId: session.id) ? "正在停止…" : "中断当前生成") {
                    HCHaptics.medium()
                    Task { _ = await store.interruptSession(workspaceJid: workspace.jid, sessionId: session.id) }
                }
                .disabled(store.isSessionStopping(workspaceJid: workspace.jid, sessionId: session.id))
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
        .listRowBackground(isSelected ? palette.accentSoft.opacity(0.45) : directoryRowBackground)
    }
}
