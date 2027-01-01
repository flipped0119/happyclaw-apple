import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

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
            prefersPopover: sidebar || sizeClass == .regular,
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
            popoverWidth: 360,
            popoverHeight: 520,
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
                    ToolbarItem(placement: .primaryAction) {
                        Button("新建工作区", systemImage: "folder.badge.plus") {
                            choose(.toolbar(.newWorkspace))
                        }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("chat-list-scope-new-workspace")
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { dismiss() }
                            .accessibilityIdentifier("chat-list-scope-done")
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
        VStack(spacing: 0) {
            ScopeSearchField(query: $query)
            List {
                if !projection.isSearching {
                    Button { choose(.select(.all)) } label: {
                        ScopeRowLabel(
                            name: "全部", count: sidebar.candidates.keys.reduce(0) { $0 + feed.conversationCount(in: $1) },
                            selected: scope == .all, signal: nil
                        ) {
                            Image(systemName: "tray.full")
                                .hcFont(.caption, weight: .semibold)
                                .foregroundStyle(palette.textSecondary)
                                .frame(width: WorkspaceSidebarIcon.glyphColumnWidth, height: WorkspaceSidebarIcon.glyphColumnWidth)
                                .background(
                                    palette.textSecondary.opacity(palette.isDark ? 0.18 : 0.10),
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                        }
                    }
                    .accessibilityIdentifier("chat-list-scope-all")
                    .listRowInsets(ScopeRowLabel<EmptyView>.rowInsets)
                    .listRowBackground(palette.groupedCard)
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
                            .foregroundStyle(palette.accent)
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
                if !activeSavedOrder.isEmpty && !projection.isSearching {
                    Section {
                        Button("恢复默认排序", systemImage: "arrow.counterclockwise") {
                            resetCustomOrder()
                        }
                        .hcFont(.meta, weight: .medium)
                        .foregroundStyle(palette.accent)
                        .accessibilityIdentifier("chat-list-scope-reset-order")
                        .listRowBackground(palette.groupedCard)
                    }
                }
                if projection.isSearching && projection.groups.isEmpty && projection.archived.isEmpty {
                    Text("没有匹配的工作区").hcFont(.meta).foregroundStyle(palette.textSecondary)
                        .listRowBackground(palette.groupedCard)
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
            #else
            .listStyle(.inset)
            #endif
            .buttonStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            ScopeFooter(directory: scope == nil, extras: extraActions, choose: choose)
        }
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

private struct ScopeSearchField: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge
    @Binding var query: String

    var body: some View {
        let horizontalInsets = HCDuoOuterLayoutPolicy.insetGroupedAlignedPadding(
            base: 16,
            verticalToolbarEdge: toolbarVerticalEdge
        )
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(palette.textSecondary)
            TextField("搜索工作区、文件夹或智能体", text: $query)
                .textFieldStyle(.plain)
                .hcFont(.body)
                .autocorrectionDisabled()
            if !query.isEmpty {
                Button("清空搜索", systemImage: "xmark.circle.fill") { query = "" }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .foregroundStyle(palette.textSecondary)
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(palette.groupedCard, in: RoundedRectangle(cornerRadius: 12))
        .padding(horizontalInsets)
        .padding(.top, 8)
        .padding(.bottom, 2)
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

    var body: some View {
        HStack(spacing: 12) {
            glyph().frame(width: WorkspaceSidebarIcon.glyphColumnWidth)
            Text(name)
                .hcFont(.body, weight: selected ? .semibold : .regular)
                .foregroundStyle(selected ? palette.accent : palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                if let signal {
                    Circle()
                        .fill(signal == .waiting ? palette.warning : signal == .unread ? palette.accent : palette.success)
                        .frame(width: 7, height: 7)
                        .accessibilityLabel(signal.label)
                }
                if selected {
                    Image(systemName: "checkmark")
                        .hcFont(.caption, weight: .bold)
                        .foregroundStyle(palette.accent)
                        .accessibilityHidden(true)
                }
                Text("\(count)")
                    .hcFont(.meta, weight: .regular).monospacedDigit()
                    .foregroundStyle(palette.textSecondary)
            }
            .fixedSize()
            .layoutPriority(1)
        }
        .frame(minHeight: 40)
        .contentShape(Rectangle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct ScopeFooter: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.hcToolbarVerticalEdge) private var toolbarVerticalEdge
    let directory: Bool
    let extras: [HCConversationListToolbarLayout.Action]
    let choose: (WorkspaceScopeAction) -> Void

    var body: some View {
        let horizontalInsets = HCDuoOuterLayoutPolicy.insetGroupedAlignedPadding(
            base: 20,
            verticalToolbarEdge: toolbarVerticalEdge,
            verticalEdgePadding: 4
        )
        VStack(spacing: 0) {
            Divider()
                .overlay(palette.border.opacity(0.45))
            HStack(spacing: 12) {
                Button(directory ? "平铺显示对话" : "按工作区分组", systemImage: directory ? "list.bullet" : "list.bullet.indent") {
                    choose(.toolbar(.layoutToggle))
                }
                .accessibilityIdentifier("chat-list-scope-layout-toggle")
                Spacer(minLength: 0)
                if !extras.isEmpty {
                    Menu("更多操作", systemImage: "ellipsis.circle") {
                        if extras.contains(.inbox) { Button("收件箱") { choose(.toolbar(.inbox)) } }
                        if extras.contains(.commandPalette) { Button("命令面板") { choose(.toolbar(.commandPalette)) } }
                        if extras.contains(.workspaceFiles) { Button("浏览工作区文件") { choose(.toolbar(.workspaceFiles)) } }
                    }
                    .labelStyle(.iconOnly)
                }
            }
            .hcFont(.meta, weight: .medium)
            .frame(minHeight: 44)
            .padding(horizontalInsets)
            .padding(.bottom, 4)
        }
        .background(palette.groupedBackground)
    }
}
