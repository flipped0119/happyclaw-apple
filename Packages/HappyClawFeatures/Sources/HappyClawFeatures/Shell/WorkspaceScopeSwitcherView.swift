import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

enum HCWorkspaceScopeManagerPresentation: Equatable, Sendable {
    /// Pushes into the sidebar column's `NavigationStack` so workspace search/reorder/archive
    /// stays flush inside the 300pt floating glass drawer with zero protruding popover chrome.
    case navigationPush
    /// Presents as a native sheet when no sidebar `NavigationStack` wraps the trigger
    /// (compact iPhone toolbar principal item or macOS standalone `NavigationSplitView`).
    case sheet
}

/// Nonisolated presentation & menu-item rules for `WorkspaceScopeTrigger` (FLP-533).
enum HCWorkspaceScopeMenuPolicy {
    static func managerPresentation(
        isSidebarColumn: Bool,
        supportsSidebarNavigationPush: Bool
    ) -> HCWorkspaceScopeManagerPresentation {
        (isSidebarColumn && supportsSidebarNavigationPush) ? .navigationPush : .sheet
    }

    static func visibleActiveWorkspaces(
        orderedWorkspaces: [WorkspaceGroup],
        candidates: [String: HCWorkspaceAttentionCandidate],
        selectedWorkspaceJid: String?
    ) -> [WorkspaceGroup] {
        orderedWorkspaces.filter { workspace in
            if workspace.jid == selectedWorkspaceJid { return true }
            return candidates[workspace.jid]?.isArchived != true
        }
    }

    static func menuSubtitle(count: Int, signal: HCWorkspaceAttentionSignal?) -> String {
        let base = "\(count) 个对话"
        guard let signal else { return base }
        return "\(base) · \(signal.label)"
    }

    static func menuSymbolName(
        workspace: WorkspaceGroup,
        selected: Bool,
        signal: HCWorkspaceAttentionSignal?
    ) -> String {
        if selected { return "checkmark" }
        switch signal {
        case .waiting: return "exclamationmark.circle"
        case .unread: return "smallcircle.filled.circle"
        case .running: return "bolt.circle"
        case nil:
            if workspace.isHome == true || workspace.isMyHome == true {
                return "sparkles"
            }
            return HCWorkspaceAutoIconKind.classify(workspace).symbolName
        }
    }
}

enum WorkspaceScopeAction {
    case select(SessionFeed.Scope)
    case icon(WorkspaceGroup)
    case session(String)
    case toolbar(HCConversationListToolbarLayout.Action)
}

struct WorkspaceScopeTrigger<TriggerLabel: View>: View {
    let store: AppStore
    let scene: SceneSession
    let feed: SessionFeedModel
    let scope: SessionFeed.Scope?
    let sidebar: Bool
    let extraActions: [HCConversationListToolbarLayout.Action]
    let onOpenManager: () -> Void
    let perform: (WorkspaceScopeAction) -> Void
    @ViewBuilder let label: (Bool) -> TriggerLabel

    private var selectedJid: String? {
        if case let .workspace(jid) = scope { return jid }
        return nil
    }

    private func hasAttention(candidates: Dictionary<String, HCWorkspaceAttentionCandidate>.Values) -> Bool {
        guard let scope, case .workspace = scope else { return false }
        return HCWorkspaceAttentionProjection.hasOtherWorkspaceAttention(
            scope: scope, candidates: candidates
        )
    }

    var body: some View {
        let projection = WorkspaceSidebarProjection(
            store: store, account: scene.accountSession, mode: .all, query: "", manualOpen: false
        )
        let savedCustomOrder = HCSessionSwitchHistoryStore.savedCustomWorkspaceOrder(
            for: store, account: scene.accountSession
        )
        let orderedWorkspaces = projection.orderedWorkspaces(customOrder: savedCustomOrder)
        let activeWorkspaces = HCWorkspaceScopeMenuPolicy.visibleActiveWorkspaces(
            orderedWorkspaces: orderedWorkspaces,
            candidates: projection.candidates,
            selectedWorkspaceJid: selectedJid
        )
        let attention = hasAttention(candidates: projection.candidates.values)
        let title = scope == nil ? "工作区" : feed.scopeTitle
        let totalCount = projection.candidates.keys.reduce(0) { $0 + feed.conversationCount(in: $1) }
        let directory = (scope == nil)

        Menu {
            Section {
                Button {
                    HCHaptics.selection()
                    perform(.select(.all))
                } label: {
                    Text("全部工作区")
                    Text("\(totalCount) 个对话")
                    Image(systemName: scope == .all ? "checkmark" : "tray.full")
                }
                .accessibilityIdentifier("chat-list-scope-all")
            }

            if !activeWorkspaces.isEmpty {
                Section("工作区") {
                    ForEach(activeWorkspaces) { ws in
                        let selected = selectedJid == ws.jid
                        let signal = projection.candidates[ws.jid]?.primarySignal
                        let count = feed.conversationCount(in: ws.jid)
                        Button {
                            HCHaptics.selection()
                            HCSessionSwitchHistoryStore.shared.recordHumanInteraction(
                                for: store,
                                account: scene.accountSession,
                                workspaceJid: ws.jid,
                                sessionId: nil,
                                at: store.now()
                            )
                            perform(.select(.workspace(ws.jid)))
                        } label: {
                            Text(ws.name)
                            Text(HCWorkspaceScopeMenuPolicy.menuSubtitle(count: count, signal: signal))
                            Image(
                                systemName: HCWorkspaceScopeMenuPolicy.menuSymbolName(
                                    workspace: ws,
                                    selected: selected,
                                    signal: signal
                                )
                            )
                        }
                        .accessibilityIdentifier("chat-list-scope-\(ws.jid)")
                    }
                }
            }

            Section {
                if !sidebar {
                    Button {
                        HCHaptics.selection()
                        perform(.toolbar(.layoutToggle))
                    } label: {
                        Label(
                            directory ? "平铺显示对话" : "按工作区分组",
                            systemImage: directory ? "list.bullet" : "list.bullet.indent"
                        )
                    }
                    .accessibilityIdentifier("chat-list-scope-layout-toggle")
                }

                if extraActions.contains(.inbox) {
                    Button {
                        HCHaptics.selection()
                        perform(.toolbar(.inbox))
                    } label: {
                        Label("收件箱", systemImage: "tray")
                    }
                }
                if extraActions.contains(.commandPalette) {
                    Button {
                        HCHaptics.selection()
                        perform(.toolbar(.commandPalette))
                    } label: {
                        Label("命令面板", systemImage: "command")
                    }
                }
                if extraActions.contains(.workspaceFiles) {
                    Button {
                        HCHaptics.selection()
                        perform(.toolbar(.workspaceFiles))
                    } label: {
                        Label("浏览工作区文件", systemImage: "folder")
                    }
                }
                Button {
                    HCHaptics.selection()
                    perform(.toolbar(.newWorkspace))
                } label: {
                    Label("新建工作区…", systemImage: "folder.badge.plus")
                }
                .accessibilityIdentifier("chat-list-scope-new-workspace")

                Button {
                    HCHaptics.selection()
                    onOpenManager()
                } label: {
                    Label("管理与排序工作区…", systemImage: "slider.horizontal.3")
                }
                .accessibilityIdentifier("chat-list-scope-manage")
            }
        } label: {
            label(attention)
        }
        .menuIndicator(.hidden)
        .menuOrder(.fixed)
        .accessibilityLabel("切换工作区，当前\(title)\(attention ? "，其他工作区有待处理、未读或运行中的会话" : "")")
        .accessibilityIdentifier("chat-list-scope-menu")
    }
}

/// Hosts the full search / drag-to-reorder / archive workspace manager either pushed inside the
/// sidebar column's `NavigationStack` (100% flush inside the 300pt floating glass drawer) or as a
/// clean native sheet when no sidebar navigation stack wraps the trigger.
struct WorkspaceScopeManagerModifier: ViewModifier {
    @Binding var isPresented: Bool
    let presentation: HCWorkspaceScopeManagerPresentation
    let store: AppStore
    let scene: SceneSession
    let feed: SessionFeedModel
    let scope: SessionFeed.Scope?
    let extraActions: [HCConversationListToolbarLayout.Action]
    let perform: (WorkspaceScopeAction) -> Void
    @State private var pending: WorkspaceScopeAction?

    func body(content: Content) -> some View {
        switch presentation {
        case .navigationPush:
            content.navigationDestination(isPresented: $isPresented) {
                managerView(embeddedInNavigationStack: true)
            }
        case .sheet:
            content.background {
                Color.clear
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .sheet(isPresented: $isPresented) {
                        managerView(embeddedInNavigationStack: false)
                            #if canImport(UIKit)
                            .hcMediumOrLargeSheetDetents()
                            .presentationDragIndicator(.visible)
                            #else
                            .hcAdaptiveSheetFrame(minWidth: 360, idealWidth: 400, minHeight: 460, idealHeight: 560)
                            #endif
                    }
            }
        }
    }

    @ViewBuilder
    private func managerView(embeddedInNavigationStack: Bool) -> some View {
        WorkspaceScopeSwitcherView(
            store: store,
            account: scene.accountSession,
            feed: feed,
            scope: scope,
            extraActions: extraActions,
            sidebar: WorkspaceSidebarProjection(
                store: store, account: scene.accountSession, mode: .all, query: "", manualOpen: false
            ),
            embeddedInNavigationStack: embeddedInNavigationStack
        ) { action in
            HCHaptics.selection()
            pending = action
            isPresented = false
        }
        .onDisappear {
            guard !isPresented, let action = pending else { return }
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
    var embeddedInNavigationStack: Bool = false
    let choose: (WorkspaceScopeAction) -> Void

    var body: some View {
        Group {
            if embeddedInNavigationStack {
                configuredScopeContent
                    #if canImport(UIKit)
                    .toolbarVisibility(.visible, for: .navigationBar)
                    .containerBackground(Color.clear, for: .navigation)
                    #endif
            } else {
                NavigationStack {
                    configuredScopeContent
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-list-scope-switcher")
    }

    private var configuredScopeContent: some View {
        scopeContent
            .navigationTitle(embeddedInNavigationStack ? "管理工作区" : "切换工作区")
            #if canImport(UIKit)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if embeddedInNavigationStack {
                    ToolbarItem(placement: .primaryAction) {
                        Button("新建工作区", systemImage: "folder.badge.plus") {
                            choose(.toolbar(.newWorkspace))
                        }
                        .labelStyle(.iconOnly)
                        .accessibilityIdentifier("chat-list-scope-new-workspace")
                    }
                } else {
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
        .background(embeddedInNavigationStack ? Color.clear : palette.groupedBackground)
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
