import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Native iOS `List(.insetGrouped)` workspace manager with search, collapsible workspaces,
/// per-workspace session pagination, swipe actions, and Persona-style sheet bars.
struct WorkspacesFeatureView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @State private var searchText = ""
    @State private var showCreateWorkspace = false
    @State private var newName = ""
    @State private var newFolder = ""
    @State private var newMode = "host"
    @State private var workspacePendingDelete: WorkspaceGroup?

    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var totalSessionCount: Int {
        store.sessionsByWorkspace.values.reduce(0) { $0 + $1.count }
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

    var body: some View {
        NavigationStack {
            List {
                if trimmedQuery.isEmpty {
                    Section {
                        LabeledContent("工作区总数", value: "\(store.workspaces.count)")
                        LabeledContent("会话总数") {
                            if store.isLoadingSessions && totalSessionCount == 0 {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("\(totalSessionCount)")
                            }
                        }
                        LabeledContent("实时通道", value: store.wsConnected ? "已连接" : "重连中")
                    }
                }

                if let error = store.chatError, totalSessionCount == 0 {
                    Section {
                        VStack(alignment: .leading, spacing: 8) {
                            Label(error, systemImage: "exclamationmark.triangle.fill")
                                .font(.footnote)
                                .foregroundStyle(palette.danger)
                            Button("重新加载工作区与会话") {
                                Task { await store.refreshWorkspaces() }
                            }
                            .font(.caption.weight(.semibold))
                        }
                    }
                }

                ForEach(filteredWorkspaces) { workspace in
                    workspaceSection(workspace)
                }
            }
            #if os(iOS)
            .listStyle(.insetGrouped)
            #endif
            .searchable(text: $searchText, prompt: "搜索工作区或会话")
            .navigationTitle("工作区")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showCreateWorkspace = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("新建工作区")
                }
            }
            .refreshable {
                await store.refreshWorkspaces()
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
            .sheet(isPresented: $showCreateWorkspace) {
                NavigationStack {
                    Form {
                        Section("基本信息") {
                            TextField("工作区名称（如：产品研发）", text: $newName)
                            TextField("目录标识（可选，留空自动生成）", text: $newFolder)
                                #if os(iOS)
                                .textInputAutocapitalization(.never)
                                #endif
                                .autocorrectionDisabled()
                        }
                        Section("运行模式") {
                            Picker("执行环境", selection: $newMode) {
                                Text("Host 宿主机").tag("host")
                                Text("Container 隔离容器").tag("container")
                            }
                            .pickerStyle(.segmented)
                        }
                    }
                    .navigationTitle("新建工作区")
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar {
                        HCSheetClose { showCreateWorkspace = false }
                        HCSheetConfirm("创建", disabled: newName.trimmingCharacters(in: .whitespaces).isEmpty) {
                            let name = newName
                            let folder = newFolder
                            let mode = newMode
                            showCreateWorkspace = false
                            newName = ""
                            newFolder = ""
                            Task { await store.createWorkspace(name: name, folder: folder, executionMode: mode) }
                        }
                    }
                }
                .presentationDetents([.medium])
            }
        }
    }

    private func workspaceSection(_ workspace: WorkspaceGroup) -> some View {
        let isProtectedHome = (workspace.isHome == true) || (workspace.isMyHome == true)
        let matched = matchedSessions(in: workspace)
        let isSearching = !trimmedQuery.isEmpty
        let isExpanded = isSearching || store.isWorkspaceExpanded(workspace.jid)
        let limit = isSearching ? matched.count : store.visibleSessionLimit(for: workspace.jid)
        let visible = Array(matched.prefix(limit))
        let remaining = max(0, matched.count - visible.count)

        return Section {
            if isExpanded {
                if visible.isEmpty {
                    Button {
                        Task { _ = await store.createSession(in: workspace.jid) }
                    } label: {
                        Label("新建首个会话", systemImage: "plus.bubble")
                            .foregroundStyle(palette.accent)
                    }
                } else {
                    ForEach(visible) { session in
                        sessionRow(workspace: workspace, session: session)
                    }

                    if remaining > 0 {
                        Button {
                            withAnimation(.snappy) {
                                store.showMoreSessions(in: workspace.jid)
                            }
                        } label: {
                            Label("展开更多会话（剩余 \(remaining) 条）", systemImage: "chevron.down.circle")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(palette.accent)
                        }
                    } else if !isSearching && matched.count > AppStore.initialSessionsPerWorkspace {
                        Button {
                            withAnimation(.snappy) {
                                store.collapseSessionsPage(in: workspace.jid)
                            }
                        } label: {
                            Label("收起至前 \(AppStore.initialSessionsPerWorkspace) 条", systemImage: "chevron.up.circle")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        } header: {
            HStack(spacing: 8) {
                Button {
                    withAnimation(.snappy(duration: 0.22)) {
                        store.toggleWorkspaceExpanded(workspace.jid)
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        if let emoji = workspace.agentProfileAvatarEmoji, !emoji.isEmpty {
                            Text(emoji)
                        } else {
                            HCBrandMark(size: 16)
                        }
                        Text(workspace.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                        Text("\(matched.count)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        if matched.contains(where: \.isRunning) {
                            Circle()
                                .fill(palette.success)
                                .frame(width: 6, height: 6)
                        }
                        Spacer(minLength: 4)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Menu {
                    Button {
                        Task { _ = await store.createSession(in: workspace.jid) }
                    } label: {
                        Label("新建会话", systemImage: "plus.bubble")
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
            }
            .textCase(nil)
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

    private func sessionRow(workspace: WorkspaceGroup, session: SessionInfo) -> some View {
        let isSelected = store.selectedWorkspaceJid == workspace.jid && store.selectedSessionId == session.id
        let draft = store.draftText(for: workspace.jid, sessionId: session.id)
        return Button {
            Task { await store.selectSession(workspaceJid: workspace.jid, sessionId: session.id, switchToChat: true) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: session.isPinned ? "pin.fill" : "bubble.left")
                    .font(.caption)
                    .foregroundStyle(isSelected ? palette.accent : .secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.name)
                        .font(.subheadline.weight(isSelected ? .semibold : .regular))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if let draft {
                        Text("[草稿] \(draft)")
                            .font(.caption2)
                            .foregroundStyle(palette.accent)
                            .lineLimit(1)
                    } else if let preview = session.lastMessagePreview, !preview.isEmpty {
                        Text(preview)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if session.isRunning {
                    HCStatusBadge("运行中", tone: .success, showDot: true)
                } else if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                }
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                Task { await store.deleteSession(workspaceJid: workspace.jid, sessionId: session.id) }
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }
}
