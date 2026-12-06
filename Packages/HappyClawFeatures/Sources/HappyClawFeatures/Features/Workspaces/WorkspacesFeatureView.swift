import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

private struct WorkspaceSessionRoute: Hashable {
    let workspaceJid: String
    let sessionId: String
}

/// Native iOS `.insetGrouped` workspace manager using `DisclosureGroup` rows inside grouped sections
/// so collapsed workspaces render as crisp Apple-native rounded cards instead of floating empty headers.
/// Session taps push `ChatFeatureView` directly inside this tab's own `NavigationStack` (matching Scarf/Hermex
/// per-tab stack isolation) so swiping back or tapping `< 工作区` always returns cleanly to the workspace list.
struct WorkspacesFeatureView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var navigationPath: [WorkspaceSessionRoute] = []
    @State private var searchText = ""
    @State private var pinFeedbackTrigger = 0
    @State private var showCreateWorkspace = false
    @State private var newName = ""
    @State private var newFolder = ""
    @State private var newMode = "host"
    @State private var newWorkMode = "single"
    @State private var newCustomCwd = ""
    @State private var showHostDirPicker = false
    @State private var workspaceForFiles: WorkspaceGroup?
    @State private var workspacePendingDelete: WorkspaceGroup?
    @State private var workspacePendingRename: WorkspaceGroup?
    @State private var renameDraft = ""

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
        NavigationStack(path: $navigationPath) {
            List {
                if trimmedQuery.isEmpty {
                    Section("概览") {
                        LabeledContent("工作区总数", value: "\(store.workspaces.count)")
                            .selectionDisabled(true)
                        LabeledContent("会话总数") {
                            if store.isLoadingSessions && totalSessionCount == 0 {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("\(totalSessionCount)")
                                    .monospacedDigit()
                            }
                        }
                        .selectionDisabled(true)
                        LabeledContent("实时通道") {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(store.wsConnected ? palette.success : palette.warning)
                                    .frame(width: 7, height: 7)
                                Text(store.wsConnected ? "已连接" : "重连中")
                                    .foregroundStyle(store.wsConnected ? palette.success : .secondary)
                            }
                        }
                        .selectionDisabled(true)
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

                if filteredWorkspaces.isEmpty {
                    if !trimmedQuery.isEmpty {
                        ContentUnavailableView.search(text: searchText)
                            .listRowBackground(Color.clear)
                    } else {
                        ContentUnavailableView(
                            "暂无工作区",
                            systemImage: "square.stack.3d.up",
                            description: Text("点击右上角 + 新建工作区。")
                        )
                        .listRowBackground(Color.clear)
                    }
                } else {
                    Section("全部工作区（\(filteredWorkspaces.count)）") {
                        ForEach(filteredWorkspaces) { workspace in
                            workspaceDisclosureRow(workspace)
                        }
                    }
                }
            }
            .hcGroupedListStyle()
            .hcListDensity()
            .sensoryFeedback(.impact(weight: .medium), trigger: pinFeedbackTrigger)
            .searchable(text: $searchText, prompt: "搜索工作区或会话")
            .navigationTitle("工作区")
            .navigationDestination(for: WorkspaceSessionRoute.self) { route in
                ChatFeatureView()
                    #if os(iOS)
                    .toolbar(.hidden, for: .tabBar)
                    #endif
                    .task(id: "\(route.workspaceJid)#\(route.sessionId)") {
                        if store.selectedWorkspaceJid != route.workspaceJid || store.selectedSessionId != route.sessionId {
                            await store.selectSession(
                                workspaceJid: route.workspaceJid,
                                sessionId: route.sessionId,
                                switchToChat: false
                            )
                        }
                    }
            }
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
            .alert(
                "重命名工作区",
                isPresented: Binding(
                    get: { workspacePendingRename != nil },
                    set: { if !$0 { workspacePendingRename = nil } }
                )
            ) {
                TextField("工作区名称", text: $renameDraft)
                Button("取消", role: .cancel) { workspacePendingRename = nil }
                Button("保存") {
                    if let target = workspacePendingRename {
                        let nextName = renameDraft
                        workspacePendingRename = nil
                        Task { await store.renameWorkspace(jid: target.jid, name: nextName) }
                    }
                }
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
                        Section("运行模式与工作方式") {
                            Picker("执行环境", selection: $newMode) {
                                Text("Host 宿主机").tag("host")
                                Text("Container 隔离容器").tag("container")
                            }
                            .pickerStyle(.segmented)

                            Picker("工作方式", selection: $newWorkMode) {
                                Text("单任务").tag("single")
                                Text("多任务（后台派发）").tag("multi")
                            }
                            .pickerStyle(.segmented)
                        }
                        if newMode == "host" {
                            Section {
                                Button {
                                    showHostDirPicker = true
                                } label: {
                                    HStack {
                                        Label("选择宿主机目录", systemImage: "folder.badge.gearshape")
                                        Spacer()
                                        Text(newCustomCwd.isEmpty ? "默认工作区目录" : newCustomCwd)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                                if !newCustomCwd.isEmpty {
                                    Button("恢复默认目录", role: .destructive) {
                                        newCustomCwd = ""
                                    }
                                    .font(.caption)
                                }
                            } header: {
                                Text("工作目录（可选）")
                            } footer: {
                                Text("可将 Host 工作区直接绑定到宿主机已有代码仓库或项目文件夹。")
                            }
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
                            let workMode = newWorkMode
                            let cwd = newCustomCwd
                            showCreateWorkspace = false
                            newName = ""
                            newFolder = ""
                            newCustomCwd = ""
                            newWorkMode = "single"
                            Task {
                                await store.createWorkspace(
                                    name: name,
                                    folder: folder,
                                    executionMode: mode,
                                    customCwd: cwd.isEmpty ? nil : cwd,
                                    workMode: workMode
                                )
                            }
                        }
                    }
                    .sheet(isPresented: $showHostDirPicker) {
                        HostDirectoryPickerSheet(selectedPath: $newCustomCwd)
                    }
                }
                .presentationDetents([.large])
            }
            .sheet(item: $workspaceForFiles) { ws in
                WorkspaceFilesBrowserSheet(workspace: ws, sessionId: nil)
            }
        }
    }

    @ViewBuilder
    private func workspaceDisclosureRow(_ workspace: WorkspaceGroup) -> some View {
        let isProtectedHome = (workspace.isHome == true) || (workspace.isMyHome == true)
        let matched = matchedSessions(in: workspace)
        let isSearching = !trimmedQuery.isEmpty
        let isExpanded = isSearching || store.isWorkspaceExpanded(workspace.jid)
        let limit = isSearching ? matched.count : store.visibleSessionLimit(for: workspace.jid)
        let visible = Array(matched.prefix(limit))
        let remaining = max(0, matched.count - visible.count)

        // Flat sibling rows instead of `DisclosureGroup` so workspace swipeActions/contextMenu
        // never propagate onto child session rows (prevents duplicate "置顶" & accidental workspace delete).
        Button {
            guard !isSearching else { return }
            HCHaptics.light()
            withAnimation(.snappy(duration: 0.22)) {
                store.toggleWorkspaceExpanded(workspace.jid)
            }
        } label: {
            HStack(spacing: 10) {
                if let emoji = workspace.agentProfileAvatarEmoji, !emoji.isEmpty {
                    Text(emoji)
                        .font(.title3)
                        .frame(width: 28, height: 28)
                } else {
                    HCBrandMark(size: 24)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(workspace.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                        if isProtectedHome {
                            Text("主空间")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(palette.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(palette.accentSoft))
                        } else if workspace.isPinned {
                            Image(systemName: "pin.fill")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                                .hcSymbolBounce(value: workspace.isPinned)
                        }
                    }
                    Text("\(workspace.agentProfileName ?? "HappyClaw") · \(workspace.executionMode == "container" ? "Container" : "Host")\(workspace.customCwd.map { " · \(($0 as NSString).lastPathComponent)" } ?? "")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if matched.contains(where: \.isRunning) {
                    Circle()
                        .fill(palette.success)
                        .frame(width: 7, height: 7)
                }

                if store.isLoadingSessions && matched.isEmpty {
                    ProgressView().controlSize(.mini)
                } else {
                    Text("\(matched.count)")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                }

                Image(systemName: "chevron.right")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.textMuted)
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
            }
            .padding(.vertical, 2)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if !isProtectedHome {
                Button {
                    pinFeedbackTrigger += 1
                    Task {
                        await store.togglePinWorkspace(workspace)
                    }
                } label: {
                    Label(
                        workspace.isPinned ? "取消置顶" : "置顶",
                        systemImage: workspace.isPinned ? "pin.slash.fill" : "pin.fill"
                    )
                }
                .tint(.orange)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !isProtectedHome {
                Button(role: .destructive) {
                    workspacePendingDelete = workspace
                } label: {
                    Label("删除", systemImage: "trash")
                }
            }
            Button {
                renameDraft = workspace.name
                workspacePendingRename = workspace
            } label: {
                Label("重命名", systemImage: "pencil")
            }
            .tint(.orange)
            Button {
                Task {
                    if let created = await store.createSession(in: workspace.jid) {
                        navigationPath.append(WorkspaceSessionRoute(workspaceJid: workspace.jid, sessionId: created.id))
                    }
                }
            } label: {
                Label("新会话", systemImage: "plus.bubble")
            }
            .tint(palette.accent)
        }
        .contextMenu {
            if !isProtectedHome {
                Button {
                    pinFeedbackTrigger += 1
                    Task { await store.togglePinWorkspace(workspace) }
                } label: {
                    Label(
                        workspace.isPinned ? "取消置顶工作区" : "置顶工作区",
                        systemImage: workspace.isPinned ? "pin.slash" : "pin"
                    )
                }
            }
            Button {
                Task {
                    if let created = await store.createSession(in: workspace.jid) {
                        navigationPath.append(WorkspaceSessionRoute(workspaceJid: workspace.jid, sessionId: created.id))
                    }
                }
            } label: {
                Label("新建会话", systemImage: "plus.bubble")
            }
            Button {
                workspaceForFiles = workspace
            } label: {
                Label("浏览工作区文件与目录", systemImage: "folder")
            }
            if workspace.executionMode != "container" && workspace.readOnly != true {
                Button {
                    Task { await store.openWorkspaceDirectoryOnHost(workspaceJid: workspace.jid, sessionId: nil) }
                } label: {
                    Label("在宿主机打开目录", systemImage: "arrow.up.forward.app")
                }
            }
            if workspace.readOnly != true {
                Button {
                    let next = workspace.workMode == "multi" ? "single" : "multi"
                    Task { await store.updateWorkspaceWorkMode(jid: workspace.jid, workMode: next) }
                } label: {
                    Label(
                        workspace.workMode == "multi" ? "切换为单任务模式" : "切换为多任务模式",
                        systemImage: workspace.workMode == "multi" ? "square" : "square.stack.3d.up"
                    )
                }
            }
            Button {
                renameDraft = workspace.name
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
            if store.isLoadingSessions && visible.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在加载会话…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.leading, 14)
            } else if visible.isEmpty {
                Button {
                    Task {
                        if let created = await store.createSession(in: workspace.jid) {
                            navigationPath.append(WorkspaceSessionRoute(workspaceJid: workspace.jid, sessionId: created.id))
                        }
                    }
                } label: {
                    Label("新建首个会话", systemImage: "plus.bubble")
                        .foregroundStyle(palette.accent)
                }
                .padding(.leading, 14)
            } else {
                ForEach(visible) { session in
                    sessionRow(workspace: workspace, session: session)
                        .padding(.leading, 12)
                        .id("\(workspace.jid)#\(session.id)")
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
                    .padding(.leading, 14)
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
                    .padding(.leading, 14)
                }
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

    private func sessionRow(workspace: WorkspaceGroup, session: SessionInfo) -> some View {
        let isSelected = store.selectedWorkspaceJid == workspace.jid && store.selectedSessionId == session.id
        let draft = store.draftText(for: workspace.jid, sessionId: session.id)
        return Button {
            HCHaptics.light()
            navigationPath.append(WorkspaceSessionRoute(workspaceJid: workspace.jid, sessionId: session.id))
            Task {
                await store.selectSession(workspaceJid: workspace.jid, sessionId: session.id, switchToChat: false)
            }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: session.isPinned ? "pin.fill" : "bubble.left")
                    .font(.caption)
                    .foregroundStyle(session.isPinned ? .orange : (isSelected ? palette.accent : .secondary))
                    .hcSymbolReplace()
                    .hcSymbolBounce(value: session.isPinned)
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
                if let rel = HCRelativeTimeFormatter.string(from: session.lastActiveAt ?? session.createdAt) {
                    Text(rel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
                if session.isRunning {
                    HCStatusBadge("运行中", tone: .success, showDot: true)
                } else if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accent)
                }
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                pinFeedbackTrigger += 1
                Task { await store.togglePinSession(workspaceJid: workspace.jid, session: session) }
            } label: {
                Label(
                    session.isPinned ? "取消置顶" : "置顶",
                    systemImage: session.isPinned ? "pin.slash.fill" : "pin.fill"
                )
            }
            .tint(.orange)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                Task { await store.deleteSession(workspaceJid: workspace.jid, sessionId: session.id) }
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
        .contextMenu {
            Button {
                pinFeedbackTrigger += 1
                Task { await store.togglePinSession(workspaceJid: workspace.jid, session: session) }
            } label: {
                Label(
                    session.isPinned ? "取消置顶会话" : "置顶会话",
                    systemImage: session.isPinned ? "pin.slash" : "pin"
                )
            }
            Button(role: .destructive) {
                Task { await store.deleteSession(workspaceJid: workspace.jid, sessionId: session.id) }
            } label: {
                Label("删除会话", systemImage: "trash")
            }
        }
    }
}
