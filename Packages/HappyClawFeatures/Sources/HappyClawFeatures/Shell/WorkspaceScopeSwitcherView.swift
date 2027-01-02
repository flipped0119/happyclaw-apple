import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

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

    private var surfacePolicy: HCWorkspaceScopeSwitcherSurfacePolicy {
        .resolve(embeddedInNavigationStack: embeddedInNavigationStack)
    }

    private var rowSeparatorVisibility: Visibility {
        surfacePolicy.hidesRowSeparators ? .hidden : .automatic
    }

    private var activeRowInsets: EdgeInsets {
        surfacePolicy.usesPlainTranslucentListStyle
            ? ScopeRowLabel<EmptyView>.embeddedGlassRowInsets
            : ScopeRowLabel<EmptyView>.rowInsets
    }

    private var sectionHeaderInsets: EdgeInsets {
        EdgeInsets(top: 12, leading: 16, bottom: 4, trailing: 16)
    }

    @ViewBuilder
    private func embeddedSectionHeader(_ title: String) -> some View {
        Text(title)
            .hcFont(.micro, weight: .semibold)
            .foregroundStyle(palette.textMuted)
            .frame(maxWidth: .infinity, alignment: .leading)
            .listRowInsets(sectionHeaderInsets)
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .accessibilityAddTraits(.isHeader)
    }

    @ViewBuilder
    private func scopeRowBackground(selected: Bool = false) -> some View {
        if surfacePolicy.usesOpaqueGroupedCardRowBackground {
            palette.groupedCard
        } else if selected {
            RoundedRectangle(
                cornerRadius: SessionFeedListRowStyle.sidebarSelectionCornerRadius,
                style: .continuous
            )
            .fill(SessionFeedListRowStyle.sidebarSelectionFill(isDark: palette.isDark))
            .padding(.horizontal, SessionFeedListRowStyle.sidebarSelectionHorizontalInset)
        } else {
            Color.clear
        }
    }

    var body: some View {
        Group {
            if embeddedInNavigationStack {
                embeddedScopeContent
                    #if canImport(UIKit)
                    .toolbarVisibility(surfacePolicy.navigationBarVisibility, for: .navigationBar)
                    .containerBackground(Color.clear, for: .navigation)
                    .background {
                        if surfacePolicy.preservesInteractivePopGesture {
                            HCNavigationInteractivePopEnabler()
                        }
                    }
                    #endif
            } else {
                NavigationStack {
                    standaloneSheetContent
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-list-scope-switcher")
    }

    private var embeddedScopeContent: some View {
        scopeContent
    }

    private var standaloneSheetContent: some View {
        scopeContent
            .navigationTitle(surfacePolicy.navigationTitle)
            #if canImport(UIKit)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("新建工作区", systemImage: surfacePolicy.newWorkspaceSymbolName) {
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

        let baseList = List {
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
                    .listRowInsets(activeRowInsets)
                    .listRowBackground(scopeRowBackground(selected: scope == .all))
                    .listRowSeparator(rowSeparatorVisibility)
                }
                .listSectionSeparator(rowSeparatorVisibility)
            }
            if !projection.attention.isEmpty {
                Section {
                    if surfacePolicy.usesPlainTranslucentListStyle {
                        embeddedSectionHeader("进行中 / 待处理")
                    }
                    ForEach(projection.attention.items) { item in
                        row(item.workspace, identifier: "chat-list-attention-\(item.id)")
                    }
                } header: {
                    if !surfacePolicy.usesPlainTranslucentListStyle {
                        Text("进行中 / 待处理")
                    }
                }
                .listSectionSeparator(rowSeparatorVisibility)
            }
            ForEach(projection.groups) { group in
                let expanded = prefs?.isAgentExpandedAll(group.id) ?? true
                let slice = sidebar.slice(group, selected: selectedJid, showAll: expanded || projection.isSearching)
                let groupTitle = sidebar.agentNames[group.id] ?? group.title
                Section {
                    if surfacePolicy.usesPlainTranslucentListStyle {
                        embeddedSectionHeader(groupTitle)
                    }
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
                        .listRowInsets(activeRowInsets)
                        .listRowBackground(scopeRowBackground())
                        .listRowSeparator(rowSeparatorVisibility)
                    }
                } header: {
                    if !surfacePolicy.usesPlainTranslucentListStyle {
                        Text(groupTitle)
                    }
                }
                .listSectionSeparator(rowSeparatorVisibility)
            }
            if !projection.archived.isEmpty {
                Section {
                    if surfacePolicy.usesPlainTranslucentListStyle && projection.isSearching {
                        embeddedSectionHeader("已归档")
                    }
                    if !projection.isSearching {
                        Button("已归档（\(projection.archived.count)）",
                               systemImage: archivedExpanded ? "chevron.up" : "chevron.down") {
                            HCHaptics.light()
                            archivedExpanded.toggle()
                        }
                        .hcFont(.meta)
                        .foregroundStyle(palette.textSecondary)
                        .listRowInsets(activeRowInsets)
                        .listRowBackground(scopeRowBackground())
                        .listRowSeparator(rowSeparatorVisibility)
                    }
                    if archivedExpanded || projection.isSearching {
                        ForEach(projection.archived) { workspace in
                            row(workspace)
                        }
                    }
                } header: {
                    if !surfacePolicy.usesPlainTranslucentListStyle && projection.isSearching {
                        Text("已归档")
                    }
                }
                .listSectionSeparator(rowSeparatorVisibility)
            }
            if !projection.isSearching {
                Section {
                    if surfacePolicy.usesPlainTranslucentListStyle {
                        embeddedSectionHeader("视图与操作")
                    }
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
                    .listRowInsets(activeRowInsets)
                    .listRowBackground(scopeRowBackground())
                    .listRowSeparator(rowSeparatorVisibility)

                    if extraActions.contains(.inbox) {
                        Button {
                            choose(.toolbar(.inbox))
                        } label: {
                            Label("收件箱", systemImage: "tray")
                                .hcFont(.body)
                                .foregroundStyle(palette.textPrimary)
                        }
                        .listRowInsets(activeRowInsets)
                        .listRowBackground(scopeRowBackground())
                        .listRowSeparator(rowSeparatorVisibility)
                    }
                    if extraActions.contains(.commandPalette) {
                        Button {
                            choose(.toolbar(.commandPalette))
                        } label: {
                            Label("命令面板", systemImage: "command")
                                .hcFont(.body)
                                .foregroundStyle(palette.textPrimary)
                        }
                        .listRowInsets(activeRowInsets)
                        .listRowBackground(scopeRowBackground())
                        .listRowSeparator(rowSeparatorVisibility)
                    }
                    if extraActions.contains(.workspaceFiles) {
                        Button {
                            choose(.toolbar(.workspaceFiles))
                        } label: {
                            Label("浏览工作区文件", systemImage: "folder")
                                .hcFont(.body)
                                .foregroundStyle(palette.textPrimary)
                        }
                        .listRowInsets(activeRowInsets)
                        .listRowBackground(scopeRowBackground())
                        .listRowSeparator(rowSeparatorVisibility)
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
                        .listRowInsets(activeRowInsets)
                        .listRowBackground(scopeRowBackground())
                        .listRowSeparator(rowSeparatorVisibility)
                    }
                } header: {
                    if !surfacePolicy.usesPlainTranslucentListStyle {
                        Text("视图与操作")
                    }
                }
                .listSectionSeparator(rowSeparatorVisibility)
            }
            if projection.isSearching && projection.groups.isEmpty && projection.archived.isEmpty {
                ContentUnavailableView.search(text: query)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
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
        .buttonStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .hcSoftScrollEdge()
        .background(surfacePolicy.usesTransparentNavigationContainer ? Color.clear : palette.groupedBackground)
        .onChange(of: customOrderAccountKey, initial: true) { _, newKey in
            savedOrder = customOrderStore.loadOrder()
            loadedOrderAccountKey = newKey
            hasLoadedCustomOrder = true
        }
        // Session totals include workers and automation runs. Count actual conversations as pages arrive.
        .task { await store.loadAllSessionPages() }

        #if canImport(UIKit)
        if surfacePolicy.usesInlineHeaderAndSearchBar {
            baseList
                .listStyle(.plain)
                .listSectionSpacing(0)
                .contentMargins(.top, 4, for: .scrollContent)
                .contentMargins(.bottom, 16, for: .scrollContent)
                .safeAreaInset(edge: .top, spacing: 0) {
                    WorkspaceScopeInlineHeaderAndSearch(
                        title: surfacePolicy.navigationTitle,
                        newWorkspaceSymbolName: surfacePolicy.newWorkspaceSymbolName,
                        query: $query,
                        onBack: { dismiss() },
                        onNewWorkspace: { choose(.toolbar(.newWorkspace)) }
                    )
                }
        } else if surfacePolicy.usesNativeNavigationBarSearchable {
            baseList
                .listStyle(.insetGrouped)
                .listSectionSpacing(14)
                .searchable(
                    text: $query,
                    placement: .navigationBarDrawer(displayMode: .automatic),
                    prompt: "搜索工作区"
                )
        } else {
            baseList
                .listStyle(.insetGrouped)
                .listSectionSpacing(14)
        }
        #else
        if surfacePolicy.usesInlineHeaderAndSearchBar {
            baseList
                .listStyle(.plain)
                .safeAreaInset(edge: .top, spacing: 0) {
                    WorkspaceScopeInlineHeaderAndSearch(
                        title: surfacePolicy.navigationTitle,
                        newWorkspaceSymbolName: surfacePolicy.newWorkspaceSymbolName,
                        query: $query,
                        onBack: { dismiss() },
                        onNewWorkspace: { choose(.toolbar(.newWorkspace)) }
                    )
                }
        } else if surfacePolicy.usesNativeNavigationBarSearchable {
            baseList
                .listStyle(.inset)
                .searchable(text: $query, prompt: "搜索工作区")
        } else {
            baseList
                .listStyle(.inset)
        }
        #endif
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
        .listRowInsets(activeRowInsets)
        .listRowBackground(scopeRowBackground(selected: selectedJid == ws.jid))
        .listRowSeparator(rowSeparatorVisibility)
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
    static var embeddedGlassRowInsets: EdgeInsets { EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16) }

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
