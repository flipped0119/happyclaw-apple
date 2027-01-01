import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

struct QuickWorkspaceSwitcherSheet: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss

    @State private var searchText = ""
    @State private var workspacePendingDelete: WorkspaceGroup?

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    var body: some View {
        let avatars = HCWorkspaceIconResolver.avatarJids(in: store.workspaces)
        let query = trimmedQuery
        let workspaces = filteredWorkspaces
        NavigationStack {
            List {
                ForEach(workspaces) { ws in
                    workspaceSection(ws, showsAgentAvatar: avatars.contains(ws.jid))
                }
            }
            .hcGroupedListStyle()
            .overlay {
                if !query.isEmpty && workspaces.isEmpty {
                    ContentUnavailableView(
                        "没有匹配「\(searchText.trimmingCharacters(in: .whitespacesAndNewlines))」的工作区或会话",
                        systemImage: "magnifyingglass",
                        description: Text("换个关键字试试，或检查工作区名称与会话标题。")
                    )
                }
            }
            // 半屏（.medium）时系统把搜索框放在底部工具栏，会盖住列表最后一行；固定放在导航栏下方。
            #if canImport(UIKit)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索工作区或会话")
            #else
            .searchable(text: $searchText, prompt: "搜索工作区或会话")
            #endif
            .task(id: !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                // Search must cover sessions on server pages that are not loaded yet.
                if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    await store.loadAllSessionPages()
                }
            }
            .navigationTitle("切换会话")
            #if canImport(UIKit)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                HCSheetClose { dismiss() }
            }
            .hcConfirmationDialog(
                "删除工作区「\(workspacePendingDelete?.name ?? "")」？",
                item: $workspacePendingDelete,
                titleVisibility: .visible
            ) { target in
                Button("删除工作区", role: .destructive) {
                    Task { await store.deleteWorkspace(jid: target.jid) }
                }
                Button("取消", role: .cancel) {}
            } message: { _ in
                Text("将永久删除该工作区及其下的会话记录，此操作不可撤销。")
            }
        }
    }

    private var filteredWorkspaces: [WorkspaceGroup] {
        guard !trimmedQuery.isEmpty else { return store.workspaces }
        return store.workspaces.filter { ws in
            if ws.name.lowercased().contains(trimmedQuery) || ws.folder.lowercased().contains(trimmedQuery) {
                return true
            }
            let sessions = store.sessionsByWorkspace[ws.jid] ?? []
            return sessions.contains {
                $0.name.lowercased().contains(trimmedQuery)
                    || ($0.lastMessagePreview?.lowercased().contains(trimmedQuery) ?? false)
            }
        }
    }

    private func workspaceSection(_ ws: WorkspaceGroup, showsAgentAvatar: Bool) -> some View {
        let isProtectedHome = (ws.isHome == true) || (ws.isMyHome == true)
        let allSessions = matchedSessions(in: ws)
        let isSearching = !trimmedQuery.isEmpty
        let isExpanded = isSearching || scene.isWorkspaceExpanded(ws.jid)
        let limit = isSearching ? allSessions.count : store.visibleSessionLimit(for: ws.jid)
        let visibleSessions = Array(allSessions.prefix(limit))
        let remaining = max(0, allSessions.count - visibleSessions.count) + (isSearching ? 0 : store.unloadedSessionCount(in: ws.jid))

        return Section {
            if isExpanded {
                if visibleSessions.isEmpty {
                    Button {
                        store.deferredSessionCreationWorkspaceJid = ws.jid
                        dismiss()
                    } label: {
                        Label("新建首个会话", systemImage: "plus.bubble")
                            .font(.subheadline)
                            .foregroundStyle(palette.accent)
                    }
                } else {
                    ForEach(visibleSessions) { sess in
                        switcherSessionRow(workspace: ws, session: sess)
                    }
                    if remaining > 0 {
                        Button {
                            withAnimation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion)) {
                                store.showMoreSessions(in: ws.jid)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text("还有 \(remaining) 条会话")
                                    .font(.footnote.weight(.medium))
                                Spacer()
                                Image(systemName: "chevron.down")
                                    .font(.caption2.weight(.semibold))
                            }
                            .foregroundStyle(palette.textSecondary)
                        }
                        .buttonStyle(.borderless)
                    } else if !isSearching && allSessions.count > AppStore.initialSessionsPerWorkspace {
                        Button {
                            withAnimation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion)) {
                                store.collapseSessionsPage(in: ws.jid)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text("收起至前 \(AppStore.initialSessionsPerWorkspace) 条")
                                    .font(.footnote.weight(.medium))
                                Spacer()
                                Image(systemName: "chevron.up")
                                    .font(.caption2.weight(.semibold))
                            }
                            .foregroundStyle(palette.textSecondary)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        } header: {
            switcherSectionHeader(workspace: ws, showsAgentAvatar: showsAgentAvatar, isProtectedHome: isProtectedHome, sessionCount: allSessions.count, isExpanded: isExpanded)
        }
    }

    private func matchedSessions(in ws: WorkspaceGroup) -> [SessionInfo] {
        let sessions = store.sessionsByWorkspace[ws.jid] ?? []
        guard !trimmedQuery.isEmpty else { return sessions }
        if ws.name.lowercased().contains(trimmedQuery) {
            return sessions
        }
        return sessions.filter {
            $0.name.lowercased().contains(trimmedQuery)
                || ($0.lastMessagePreview?.lowercased().contains(trimmedQuery) ?? false)
        }
    }

    private func switcherSectionHeader(workspace ws: WorkspaceGroup, showsAgentAvatar: Bool, isProtectedHome: Bool, sessionCount: Int, isExpanded: Bool) -> some View {
        HStack(spacing: 0) {
            Button {
                withAnimation(HCMotion.resolve(HCMotion.snappy, reduceMotion: reduceMotion)) {
                    scene.toggleWorkspaceExpanded(ws.jid)
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    WorkspaceSidebarIcon(
                        workspace: ws, showsAgentAvatar: showsAgentAvatar,
                        customIcon: scene.accountSession?.workspaceSidebarPrefs.customIcon(for: ws.jid)
                    )
                    Text(ws.name)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if ws.isPinned {
                        Image(systemName: "pin.fill")
                            .hcScaledFont(size: 9, weight: .semibold)
                            .foregroundStyle(palette.warning)
                    }
                    Text("\(sessionCount)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .hcNumericTransition()
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(ws.name)，\(sessionCount) 个会话")
            .accessibilityValue(isExpanded ? "已展开" : "已收起")
            .accessibilityAddTraits(.isHeader)

            Spacer(minLength: 8)

            Button {
                store.deferredSessionCreationWorkspaceJid = ws.jid
                dismiss()
            } label: {
                Image(systemName: "plus")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 36, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("在此工作区新建会话")

            if !isProtectedHome {
                Menu {
                    Button(
                        ws.isPinned ? "取消置顶工作区" : "置顶工作区",
                        systemImage: ws.isPinned ? "pin.slash" : "pin"
                    ) {
                        Task { await store.togglePinWorkspace(ws) }
                    }
                    Divider()
                    Button("删除工作区", systemImage: "trash", role: .destructive) {
                        workspacePendingDelete = ws
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .hcQuietMenu()
                .accessibilityLabel("工作区更多操作")
            }
        }
        .textCase(nil)
        .contextMenu {
            Button("在此工作区新建会话", systemImage: "plus.bubble") {
                store.deferredSessionCreationWorkspaceJid = ws.jid
                dismiss()
            }
            if !isProtectedHome {
                Button(
                    ws.isPinned ? "取消置顶工作区" : "置顶工作区",
                    systemImage: ws.isPinned ? "pin.slash" : "pin"
                ) {
                    Task { await store.togglePinWorkspace(ws) }
                }
                Divider()
                Button("删除工作区", systemImage: "trash", role: .destructive) {
                    workspacePendingDelete = ws
                }
            }
        }
    }

    private func switcherSessionRow(workspace ws: WorkspaceGroup, session sess: SessionInfo) -> some View {
        let isSelected = scene.selectedWorkspaceJid == ws.jid && scene.selectedSessionId == sess.id
        let draft = store.draftText(for: ws.jid, sessionId: sess.id)
        return Button {
            dismiss()
            scene.openSessionFromUserAction(workspaceJid: ws.jid, sessionId: sess.id, switchToChat: true)
        } label: {
            HStack(spacing: 8) {
                if sess.isPinned {
                    Image(systemName: "pin.fill")
                        .hcScaledFont(size: 10, weight: .semibold)
                        .foregroundStyle(palette.warning)
                        .hcSymbolBounce(value: sess.isPinned)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(sess.name)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if let draft {
                        Text("[草稿] \(draft)")
                            .font(.caption)
                            .foregroundStyle(palette.accent)
                            .lineLimit(1)
                    } else if let preview = sess.lastMessagePreview, !preview.isEmpty {
                        Text(InlineMarkdown.plainPreview(preview))
                            .font(.caption)
                            .foregroundStyle(palette.textMuted)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if store.isSessionRunning(workspaceJid: ws.jid, sessionId: sess.id) {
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
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                Task { await store.togglePinSession(workspaceJid: ws.jid, session: sess) }
            } label: {
                Label(
                    sess.isPinned ? "取消置顶" : "置顶",
                    systemImage: sess.isPinned ? "pin.slash.fill" : "pin.fill"
                )
            }
            .tint(.orange)
        }
    }
}
