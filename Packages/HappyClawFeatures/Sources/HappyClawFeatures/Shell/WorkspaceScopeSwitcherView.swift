import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Nonisolated popover sizing metrics for `WorkspaceScopeTrigger` (FLP-533): fits comfortably
/// below the top `对话 ▾` button across iPhone Duo unfolded landscape (`669pt`) and outer (`678pt`).
enum HCWorkspaceScopePopoverMetrics {
    static let width: CGFloat = 336
    static let height: CGFloat = 430
}

enum WorkspaceScopeAction {
    case select(SessionFeed.Scope)
    case icon(WorkspaceGroup)
    case session(String)
    case toolbar(HCConversationListToolbarLayout.Action)
}

struct WorkspaceScopeTrigger<Label: View>: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge
    #if canImport(UIKit)
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    #endif
    @State private var showWorkspaceScopeSwitcher = false
    @State private var pending: WorkspaceScopeAction?

    let store: AppStore
    let scene: SceneSession
    let feed: SessionFeedModel
    let scope: SessionFeed.Scope?
    let sidebar: Bool
    let extraActions: [HCConversationListToolbarLayout.Action]
    let perform: (WorkspaceScopeAction) -> Void
    @ViewBuilder let label: (Bool) -> Label

    private var usePopover: Bool {
        #if canImport(UIKit)
        HCAdaptivePresentationLock.effectivePrefersPopover(
            prefersPopover: true,
            isCompactHeight: verticalSizeClass == .compact,
            hasVerticalToolbar: toolbarVerticalEdge != nil
        )
        #else
        true
        #endif
    }

    private var hasAttention: Bool {
        guard let scope, case .workspace = scope else { return false }
        let projection = WorkspaceSidebarProjection(
            store: store, account: scene.accountSession, mode: .all, query: "", manualOpen: false
        )
        return HCWorkspaceAttentionProjection.hasOtherWorkspaceAttention(
            scope: scope, candidates: projection.candidates.values
        )
    }

    var body: some View {
        let attention = hasAttention
        let title = scope == nil ? "工作区" : feed.scopeTitle
        Button {
            HCHaptics.selection()
            showWorkspaceScopeSwitcher = true
        } label: {
            label(attention)
        }
        .accessibilityLabel("切换工作区，当前\(title)\(attention ? "，其他工作区有待处理、未读或运行中的会话" : "")")
        .accessibilityIdentifier("chat-list-scope-menu")
        .hcLockedPopoverOrSheet(
            isPresented: $showWorkspaceScopeSwitcher,
            prefersPopover: usePopover,
            popoverWidth: HCWorkspaceScopePopoverMetrics.width,
            popoverHeight: HCWorkspaceScopePopoverMetrics.height,
            popoverBackground: palette.groupedBackground
        ) {
            switcher
        }
    }

    private var switcher: some View {
        WorkspaceScopeSwitcherView(
            store: store, account: scene.accountSession, feed: feed, scope: scope, extraActions: extraActions,
            sidebar: WorkspaceSidebarProjection(
                store: store, account: scene.accountSession, mode: .all, query: "", manualOpen: false
            )
        ) { action in
            HCHaptics.selection()
            pending = action
            showWorkspaceScopeSwitcher = false
        }
        .onDisappear {
            // Let UIKit finish dismissing this presenter before asking for another sheet.
            guard let action = pending else { return }
            pending = nil
            perform(action)
        }
    }
}

struct WorkspaceScopeSwitcherView: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var archivedExpanded = false
    @State private var savedOrder: [String] = []
    @State private var loadedOrderAccountKey: String?
    @State private var hasLoadedCustomOrder = false
    let store: AppStore
    let account: AccountSession?
    let feed: SessionFeedModel
    let scope: SessionFeed.Scope?
    let extraActions: [HCConversationListToolbarLayout.Action]
    // Keep the live session scan outside the local search field's invalidation scope.
    let sidebar: WorkspaceSidebarProjection
    let choose: (WorkspaceScopeAction) -> Void

    var body: some View {
        NavigationStack {
            scopeContent
                .navigationTitle("切换工作区")
                #if canImport(UIKit)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("新建工作区", systemImage: "folder.badge.plus") {
                            choose(.toolbar(.newWorkspace))
                        }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("chat-list-scope-new-workspace")
                    }
                    HCSheetClose(
                        id: "chat-list-scope-done",
                        doneOnMac: true,
                        placement: .confirmationAction
                    ) {
                        dismiss()
                    }
                }
        }
        .accessibilityIdentifier("chat-list-scope-switcher")
    }

    @ViewBuilder
    private var scopeContent: some View {
        let activeSavedOrder = effectiveSavedOrder
        let orderedCandidates = sidebar.orderedWorkspaces(customOrder: activeSavedOrder)
            .compactMap { sidebar.candidates[$0.jid] }
        let projection = HCWorkspaceScopeSwitcherProjection(
            candidates: orderedCandidates, query: query
        )
        let isReorderEnabled = !projection.isSearching
        let prefs = account?.workspaceSidebarPrefs
        let directory = (scope == nil)

        List {
            if !projection.isSearching {
                Section {
                    Button { choose(.select(.all)) } label: {
                        ScopeRowLabel(
                            name: "全部",
                            count: sidebar.candidates.keys.reduce(0) { $0 + feed.conversationCount(in: $1) },
                            selected: scope == .all,
                            signal: nil
                        ) {
                            Image(systemName: "tray.full")
                                .hcFont(.caption, weight: .semibold)
                                .foregroundStyle(palette.textSecondary)
                                .frame(width: WorkspaceSidebarIcon.glyphColumnWidth, height: WorkspaceSidebarIcon.glyphColumnWidth)
                                .background(
                                    palette.textSecondary.opacity(palette.isDark ? 0.14 : 0.08),
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                        }
                    }
                    .accessibilityIdentifier("chat-list-scope-all")
                    .listRowInsets(ScopeRowLabel<EmptyView>.rowInsets)
                    .listRowBackground(palette.groupedCard)
                }
            }
            if !projection.attention.isEmpty {
                Section("进行中 / 待处理") {
                    ForEach(projection.attention.items) { item in
                        row(item.workspace, identifier: "chat-list-attention-\(item.id)")
                    }
                }
            }
            ForEach(projection.groups) { group in
                let expanded = prefs?.isAgentExpandedAll(group.id) ?? true
                let slice = sidebar.slice(group, selected: selectedJid, showAll: expanded || projection.isSearching)
                Section(sidebar.agentNames[group.id] ?? group.title) {
                    ForEach(slice.visible) { workspace in
                        row(workspace)
                    }
                    .hcReorderable(collectionID: group.id, isEnabled: isReorderEnabled)
                    if !projection.isSearching, slice.collapsibleCount > 0, let prefs {
                        Button(expanded ? "收起" : "展开其余 \(slice.hiddenCount) 个",
                               systemImage: expanded ? "chevron.up.circle" : "chevron.down.circle") {
                            HCHaptics.light()
                            prefs.toggleAgentExpandedAll(group.id)
                        }
                        .hcFont(.meta)
                        .foregroundStyle(palette.textSecondary)
                        .listRowBackground(palette.groupedCard)
                    }
                }
            }
            if !projection.archived.isEmpty {
                Section {
                    if !projection.isSearching {
                        Button("已归档（\(projection.archived.count)）",
                               systemImage: archivedExpanded ? "chevron.up" : "chevron.down") {
                            HCHaptics.light()
                            archivedExpanded.toggle()
                        }
                        .hcFont(.meta)
                        .foregroundStyle(palette.textSecondary)
                        .listRowBackground(palette.groupedCard)
                    }
                    if archivedExpanded || projection.isSearching {
                        ForEach(projection.archived) { workspace in
                            row(workspace)
                        }
                    }
                } header: {
                    if projection.isSearching { Text("已归档") }
                }
            }
            if !projection.isSearching {
                Section("视图与操作") {
                    Button {
                        choose(.toolbar(.layoutToggle))
                    } label: {
                        Label(
                            directory ? "平铺显示对话" : "按工作区分组",
                            systemImage: directory ? "list.bullet" : "list.bullet.indent"
                        )
                        .hcFont(.body)
                        .foregroundStyle(palette.textPrimary)
                    }
                    .accessibilityIdentifier("chat-list-scope-layout-toggle")
                    .listRowBackground(palette.groupedCard)

                    if extraActions.contains(.inbox) {
                        Button {
                            choose(.toolbar(.inbox))
                        } label: {
                            Label("收件箱", systemImage: "tray")
                                .hcFont(.body)
                                .foregroundStyle(palette.textPrimary)
                        }
                        .listRowBackground(palette.groupedCard)
                    }
                    if extraActions.contains(.commandPalette) {
                        Button {
                            choose(.toolbar(.commandPalette))
                        } label: {
                            Label("命令面板", systemImage: "command")
                                .hcFont(.body)
                                .foregroundStyle(palette.textPrimary)
                        }
                        .listRowBackground(palette.groupedCard)
                    }
                    if extraActions.contains(.workspaceFiles) {
                        Button {
                            choose(.toolbar(.workspaceFiles))
                        } label: {
                            Label("浏览工作区文件", systemImage: "folder")
                                .hcFont(.body)
                                .foregroundStyle(palette.textPrimary)
                        }
                        .listRowBackground(palette.groupedCard)
                    }
                    if !activeSavedOrder.isEmpty {
                        Button {
                            resetCustomOrder()
                        } label: {
                            Label("恢复默认排序", systemImage: "arrow.counterclockwise")
                                .hcFont(.body)
                                .foregroundStyle(palette.textSecondary)
                        }
                        .accessibilityIdentifier("chat-list-scope-reset-order")
                        .listRowBackground(palette.groupedCard)
                    }
                }
            }
            if projection.isSearching && projection.groups.isEmpty && projection.archived.isEmpty {
                ContentUnavailableView.search(text: query)
                    .listRowBackground(Color.clear)
            }
        }
        .hcReorderContainer(
            for: WorkspaceGroup.self,
            in: String.self,
            isEnabled: isReorderEnabled
        ) { sources, destination, targetGroupID in
            handleWorkspaceReorder(
                sources: sources,
                destination: destination,
                targetGroupID: targetGroupID,
                groups: projection.groups
            )
        }
        #if canImport(UIKit)
        .listStyle(.insetGrouped)
        .listSectionSpacing(14)
        .searchable(
            text: $query,
            placement: .navigationBarDrawer(displayMode: .automatic),
            prompt: "搜索工作区"
        )
        #else
        .listStyle(.inset)
        .searchable(text: $query, prompt: "搜索工作区")
        #endif
        .buttonStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .hcSoftScrollEdge()
        .background(palette.groupedBackground)
        .onChange(of: customOrderAccountKey, initial: true) { _, newKey in
            savedOrder = customOrderStore.loadOrder()
            loadedOrderAccountKey = newKey
            hasLoadedCustomOrder = true
        }
        // Session totals include workers and automation runs. Count actual conversations as pages arrive.
        .task { await store.loadAllSessionPages() }
    }

    private var customOrderAccountKey: String? {
        let namespace = store.identityNamespace
        guard !namespace.isEmpty, namespace != "signed-out" else { return nil }
        let rawUserId = store.sharedData.cachedAccountUserId ?? store.currentUser?.id
        let trimmedUserId = rawUserId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let uid = trimmedUserId, !uid.isEmpty {
            return "\(namespace).uid.\(uid)"
        }
        return namespace
    }

    private var customOrderStore: HCWorkspaceCustomOrderStore {
        HCWorkspaceCustomOrderStore(
            userDefaults: store.userDefaults,
            accountKey: customOrderAccountKey,
            isPersistent: account?.transports.persistsState ?? store.persistsSessionState
        )
    }

    private var effectiveSavedOrder: [String] {
        if hasLoadedCustomOrder && loadedOrderAccountKey == customOrderAccountKey {
            return savedOrder
        }
        return customOrderStore.loadOrder()
    }

    private func handleWorkspaceReorder(
        sources: [String],
        destination: HCReorderDestination<String>,
        targetGroupID: String,
        groups: [HCWorkspaceAgentGroup]
    ) {
        guard query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !sources.isEmpty,
              let targetGroup = groups.first(where: { $0.id == targetGroupID }) else {
            return
        }
        let targetGroupJids = targetGroup.workspaces.map(\.jid)
        let targetGroupSet = Set(targetGroupJids)
        let validSources = sources.filter { targetGroupSet.contains($0) }
        guard !validSources.isEmpty else { return }

        if groups.count == 1 {
            let reordered = customOrderStore.applyReorder(
                currentOrder: targetGroupJids,
                sources: validSources,
                destination: destination
            )
            guard reordered != targetGroupJids else { return }
            savedOrder = reordered
        } else {
            var updatedGroupJids = targetGroupJids
            HCReorderOperation(sources: validSources, destination: destination)
                .apply(to: &updatedGroupJids)
            guard updatedGroupJids != targetGroupJids else { return }
            let fullActiveOrder = groups.flatMap { group in
                group.id == targetGroupID ? updatedGroupJids : group.workspaces.map(\.jid)
            }
            savedOrder = customOrderStore.saveOrder(fullActiveOrder)
        }
        loadedOrderAccountKey = customOrderAccountKey
        hasLoadedCustomOrder = true
        HCHaptics.selection()
    }

    private func resetCustomOrder() {
        customOrderStore.resetOrder()
        savedOrder = []
        loadedOrderAccountKey = customOrderAccountKey
        hasLoadedCustomOrder = true
        HCHaptics.selection()
    }

    private var selectedJid: String? {
        if case let .workspace(jid) = scope { return jid }
        return nil
    }

    private func row(_ ws: WorkspaceGroup, identifier: String? = nil) -> some View {
        let prefs = account?.workspaceSidebarPrefs
        return Button {
            HCSessionSwitchHistoryStore.shared.recordHumanInteraction(
                for: store,
                account: account,
                workspaceJid: ws.jid,
                sessionId: nil,
                at: store.now()
            )
            choose(.select(.workspace(ws.jid)))
        } label: {
            ScopeRowLabel(
                name: ws.name, count: feed.conversationCount(in: ws.jid),
                selected: selectedJid == ws.jid, signal: sidebar.candidates[ws.jid]?.primarySignal
            ) {
                WorkspaceSidebarIcon(
                    workspace: ws, showsAgentAvatar: sidebar.avatarJids.contains(ws.jid),
                    customIcon: prefs?.customIcon(for: ws.jid)
                )
                .scopeGlyph(palette: palette)
            }
        }
        .accessibilityIdentifier(identifier ?? "chat-list-scope-\(ws.jid)")
        .listRowInsets(ScopeRowLabel<EmptyView>.rowInsets)
        .listRowBackground(palette.groupedCard)
        .contextMenu {
            if let account {
                if ws.readOnly != true {
                    Button("设置图标", systemImage: "face.smiling") { choose(.icon(ws)) }
                }
                if ws.isHome != true && ws.isMyHome != true {
                    Button(ws.isPinned ? "取消置顶工作区" : "置顶工作区", systemImage: ws.isPinned ? "pin.slash" : "pin") {
                        account.taskScope.spawn { await store.togglePinWorkspace(ws) }
                    }
                }
                if HCWorkspaceArchivePartition.canArchive(ws) {
                    let archived = account.workspaceSidebarPrefs.isArchived(ws.jid)
                    Button(archived ? "取消归档" : "归档工作区", systemImage: archived ? "tray.and.arrow.up" : "archivebox") {
                        HCHaptics.light()
                        account.workspaceSidebarPrefs.toggleArchived(ws.jid)
                    }
                }
            }
            Button("新建会话", systemImage: "square.and.pencil") { choose(.session(ws.jid)) }
        }
    }
}

private struct ScopeRowLabel<Glyph: View>: View {
    static var rowInsets: EdgeInsets { EdgeInsets(top: 5, leading: 16, bottom: 5, trailing: 16) }

    @Environment(\.hcPalette) private var palette
    let name: String
    let count: Int
    let selected: Bool
    let signal: HCWorkspaceAttentionSignal?
    @ViewBuilder let glyph: () -> Glyph

    private var signalDotColor: Color {
        switch signal {
        case .waiting: return palette.warning.opacity(0.85)
        case .unread: return palette.textPrimary.opacity(0.55)
        case .running: return palette.textSecondary.opacity(0.75)
        case nil: return .clear
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            glyph().frame(width: WorkspaceSidebarIcon.glyphColumnWidth)
            Text(name)
                .hcFont(.body, weight: selected ? .semibold : .regular)
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            Spacer(minLength: 8)
            HStack(spacing: 10) {
                if let signal {
                    Circle()
                        .fill(signalDotColor)
                        .frame(width: 6, height: 6)
                        .accessibilityLabel(signal.label)
                }
                Text("\(count)")
                    .hcFont(.meta, weight: .regular)
                    .monospacedDigit()
                    .foregroundStyle(palette.textMuted)
                if selected {
                    Image(systemName: "checkmark")
                        .hcFont(.caption, weight: .semibold)
                        .foregroundStyle(palette.textPrimary)
                        .frame(width: 14, alignment: .trailing)
                        .accessibilityHidden(true)
                }
            }
            .fixedSize()
            .layoutPriority(1)
        }
        .frame(minHeight: 40)
        .contentShape(Rectangle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
