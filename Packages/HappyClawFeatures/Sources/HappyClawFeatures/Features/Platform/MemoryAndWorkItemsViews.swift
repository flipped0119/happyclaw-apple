import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Native `.insetGrouped` Workspace Memory v2 browser with `.searchable`, Toolbar kind filter `Menu`,
/// Individual memory edits remain in HappyClaw Web.
struct MemoryFeatureView: View {
    @Environment(SceneSession.self) private var scene
    @State private var model = WorkspaceMemoryScreenModel()
    @State private var selectedKind: MemoryKind? = nil
    @State private var searchQuery = ""

    private func filtered(_ items: [WorkspaceMemoryItem]) -> [WorkspaceMemoryItem] {
        items.filter { item in
            let kindMatch = selectedKind == nil || item.kind == selectedKind
            let queryMatch = searchQuery.isEmpty
                || item.title.localizedCaseInsensitiveContains(searchQuery)
                || item.content.localizedCaseInsensitiveContains(searchQuery)
            return kindMatch && queryMatch
        }
    }

    var body: some View {
        let account = scene.accountSession
        let workspaceJid = scene.selectedWorkspaceJid
        let _ = account?.store.currentUser?.id
        let target = WorkspaceMemoryScreenModel.Target(account: account, workspaceJid: workspaceJid)
        let displaysTarget = target != nil && model.target == target
        let visibleItems = displaysTarget ? filtered(model.items) : []
        List {
            if displaysTarget, searchQuery.isEmpty, let dreamStatus = model.dreamStatus, let jid = workspaceJid {
                Section {
                    MemoryAutoDreamBannerView(status: dreamStatus, workspaceJid: jid, screen: model, account: account)
                        .id(jid)
                        .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                        .listRowBackground(Color.clear)
                }
            }
            if displaysTarget, let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if displaysTarget && model.isLoading && visibleItems.isEmpty {
                ProgressView("正在加载记忆…")
            } else if visibleItems.isEmpty {
                if !searchQuery.isEmpty {
                    ContentUnavailableView.search(text: searchQuery)
                        .listRowBackground(Color.clear)
                } else {
                    ContentUnavailableView {
                        Label("暂无工作区记忆", systemImage: "brain.head.profile")
                    } description: {
                        Text("工作区记忆会在同一工作区的多个会话之间共享，沉淀事实、决策、经验与待办。")
                    } actions: {
                        if let jid = scene.selectedWorkspaceJid {
                            OpenInWebButton(title: "在 Web 中新增记忆", route: .memory(workspaceJid: jid), systemImage: "plus")
                                .buttonStyle(.borderedProminent)
                        }
                    }
                    .listRowBackground(Color.clear)
                }
            } else {
                Section(selectedKind?.displayName ?? "全部记忆（\(visibleItems.count)）") {
                    ForEach(visibleItems) { item in
                        NavigationLink {
                            if let jid = workspaceJid, let account { MemoryDetailView(item: item, workspaceJid: jid, account: account) }
                        } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                HCStatusBadge(item.kind.displayName, tone: tone(for: item.kind))
                                Spacer()
                                Text("rev \(item.revision) · \(item.updatedAt?.prefix(10) ?? "")")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Text(item.title)
                                .font(.subheadline.weight(.semibold))
                            Text(item.content)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(4)
                        }
                        .padding(.vertical, 3)
                        }
                    }
                }
            }
        }
        .hcGroupedListStyle()
        .navigationTitle("工作区记忆")
        .searchable(text: $searchQuery, prompt: "搜索事实、决策或经验")
        .refreshable {
            async let itemsLoad: Void = model.load(for: account, workspaceJid: workspaceJid, query: searchQuery, force: true)
            async let dreamLoad: Void = model.loadDreamStatus(for: account, workspaceJid: workspaceJid, force: true)
            _ = await (itemsLoad, dreamLoad)
        }
        .task(id: target) {
            async let itemsLoad: Void = model.load(for: account, workspaceJid: workspaceJid)
            async let dreamLoad: Void = model.loadDreamStatus(for: account, workspaceJid: workspaceJid)
            _ = await (itemsLoad, dreamLoad)
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Menu {
                    Button {
                        selectedKind = nil
                    } label: {
                        Label("全部分类", systemImage: selectedKind == nil ? "checkmark" : "line.3.horizontal.decrease")
                    }
                    Divider()
                    ForEach(MemoryKind.allCases) { kind in
                        Button {
                            selectedKind = kind
                        } label: {
                            Label(kind.displayName, systemImage: selectedKind == kind ? "checkmark" : "tag")
                        }
                    }
                } label: {
                    Image(systemName: selectedKind == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
                }
                .accessibilityLabel("按记忆类型筛选")

                if let jid = scene.selectedWorkspaceJid {
                    OpenInWebButton(title: "在 Web 中管理记忆", route: .memory(workspaceJid: jid), systemImage: "square.and.pencil")
                }
            }
        }
    }

    private func tone(for kind: MemoryKind) -> HCStatusTone {
        switch kind {
        case .fact: return .neutral
        case .decision: return .accent
        case .lesson: return .success
        case .openLoop: return .warning
        }
    }
}

struct WorkItemsStandaloneView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var selectedFilter: WorkItemFilter = .all
    @State private var selectedWorkspaceJid: String? = nil
    @State private var searchText = ""

    private var account: AccountSession? {
        guard let account = scene.accountSession, !account.isClosed else { return nil }
        return account
    }

    private var multiWorkspaceJids: [String] {
        store.workspaces
            .filter { $0.workMode == "multi" }
            .map(\.jid)
            .sorted()
    }

    var body: some View {
        let activeAccount = account
        let isLoading = activeAccount?.workItemsStore.isLoadingAllWorkspaces ?? false
        let wsErrors = (activeAccount?.workItemsStore.workspaceErrors ?? [:]).sorted { $0.key < $1.key }
        let wsNames = Dictionary(store.workspaces.map { ($0.jid, $0.name) }, uniquingKeysWith: { _, latest in latest })
        let items = activeAccount?.workItemsStore.allItems ?? []
        let availableWorkspaces = WorkItemPolicy.availableWorkspaceJids(in: items, knownWorkspaces: store.workspaces)
        let filterCounts = WorkItemPolicy.counts(in: items, workspaceJid: selectedWorkspaceJid)
        let filtered = WorkItemPolicy.filter(
            items,
            by: selectedFilter,
            workspaceJid: selectedWorkspaceJid,
            query: searchText,
            workspaceNamesByJid: wsNames
        )

        List {
            DomainLoadErrorRow(keys: [PlatformDomainKey.workItems])
            ForEach(wsErrors, id: \.key) { jid, message in
                Label("\(wsNames[jid] ?? jid)：\(message)", systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                WorkItemFilterPicker(selection: $selectedFilter, counts: filterCounts)
                    .listRowBackground(dynamicTypeSize.isAccessibilitySize ? nil : Color.clear)
                    .listRowInsets(dynamicTypeSize.isAccessibilitySize ? nil : EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }

            if isLoading && items.isEmpty {
                ProgressView("正在加载后台任务…")
            } else if filtered.isEmpty {
                WorkItemsEmptyStateView(
                    filter: selectedFilter,
                    searchText: searchText,
                    workspaceName: selectedWorkspaceJid.flatMap { wsNames[$0] }
                )
                .listRowBackground(Color.clear)
            } else if selectedFilter == .all {
                let digest = WorkItemPolicy.digest(for: filtered)
                ForEach(digest.sections) { section in
                    let sectionRows = WorkItemListLayout.rows(
                        from: section.items,
                        workspaceNamesByJid: wsNames,
                        presentationFor: { activeAccount?.workItemsStore.presentation(for: $0) }
                    )
                    Section(digestSectionTitle(section: section, workspaceNamesByJid: wsNames)) {
                        ForEach(sectionRows) { row in
                            WorkItemStandaloneRow(row: row)
                                .equatable()
                                .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                                .listRowBackground(Color.clear)
                        }
                    }
                }
            } else {
                let flatRows = WorkItemListLayout.rows(
                    from: filtered,
                    workspaceNamesByJid: wsNames,
                    presentationFor: { activeAccount?.workItemsStore.presentation(for: $0) }
                )
                Section(sectionTitle(count: flatRows.count, workspaceNamesByJid: wsNames)) {
                    ForEach(flatRows) { row in
                        WorkItemStandaloneRow(row: row)
                            .equatable()
                            .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                            .listRowBackground(Color.clear)
                    }
                }
            }
        }
        .hcGroupedListStyle()
        .searchable(text: $searchText, prompt: "搜索工作项标题、摘要或工作区")
        .navigationTitle("工作项队列")
        .toolbar {
            if availableWorkspaces.count > 1 || selectedWorkspaceJid != nil {
                ToolbarItem(placement: .primaryAction) {
                    WorkItemsWorkspaceFilterMenu(
                        selectedWorkspaceJid: $selectedWorkspaceJid,
                        workspaceJids: availableWorkspaces,
                        workspaceNamesByJid: wsNames
                    )
                }
            }
        }
        .task(id: activeAccount?.id) {
            await activeAccount?.loadWorkItemsQueue()
        }
        .onChange(of: multiWorkspaceJids) { oldJids, newJids in
            guard !newJids.isEmpty, oldJids != newJids, let activeAccount else { return }
            Task { await activeAccount.loadAllWorkspaceWorkItems() }
        }
        .refreshable {
            await activeAccount?.loadWorkItemsQueue(force: true)
        }
        .onChange(of: selectedFilter) { _, _ in HCHaptics.selection() }
        .onChange(of: selectedWorkspaceJid) { _, _ in HCHaptics.selection() }
    }

    private func digestSectionTitle(section: WorkDigestSection, workspaceNamesByJid: [String: String]) -> String {
        let base = "\(section.bucket.title)（\(section.items.count)）"
        if let jid = selectedWorkspaceJid {
            let wsName = workspaceNamesByJid[jid] ?? jid
            return "\(wsName) · \(base)"
        }
        return base
    }

    private func sectionTitle(count: Int, workspaceNamesByJid: [String: String]) -> String {
        let base = selectedFilter.title
        if let jid = selectedWorkspaceJid {
            let wsName = workspaceNamesByJid[jid] ?? jid
            return "\(wsName) · \(base)（\(count)）"
        }
        return "\(base)（\(count)）"
    }
}

/// Deduplicated, stable-identity flat row model for `WorkItemsStandaloneView`'s lazy `List`.
struct WorkItemFlatRow: Identifiable, Equatable, Sendable {
    let id: String
    let item: WorkItem
    let resolvedWorkspaceName: String?
    let presentation: WorkItemPresentation?

    init(
        id: String,
        item: WorkItem,
        resolvedWorkspaceName: String?,
        presentation: WorkItemPresentation? = nil
    ) {
        self.id = id
        self.item = item
        self.resolvedWorkspaceName = resolvedWorkspaceName
        self.presentation = presentation
    }
}

enum WorkItemListLayout {
    /// Builds flat rows preserving order while guaranteeing unique `ForEach` identities even if
    /// merged multi-workspace snapshots contain duplicate work item IDs.
    static func rows(
        from items: [WorkItem],
        workspaceNamesByJid: [String: String],
        presentationFor: (WorkItem) -> WorkItemPresentation? = { _ in nil }
    ) -> [WorkItemFlatRow] {
        var seen = Set<String>()
        seen.reserveCapacity(items.count)
        var result: [WorkItemFlatRow] = []
        result.reserveCapacity(items.count)
        for item in items where seen.insert(item.id).inserted {
            let workspaceName = item.workspaceName ?? item.workspaceJid.flatMap { workspaceNamesByJid[$0] }
            result.append(WorkItemFlatRow(
                id: item.id,
                item: item,
                resolvedWorkspaceName: workspaceName,
                presentation: presentationFor(item)
            ))
        }
        return result
    }
}

private struct WorkItemStandaloneRow: View, Equatable {
    let row: WorkItemFlatRow

    var body: some View {
        NavigationLink {
            WorkItemDetailView(original: row.item)
        } label: {
            WorkflowTaskCard(
                item: row.item,
                resolvedWorkspaceName: row.resolvedWorkspaceName,
                presentation: row.presentation
            )
        }
    }
}

struct WorkItemFilterPicker: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var selection: WorkItemFilter
    let counts: WorkItemFilterCounts

    var body: some View {
        if dynamicTypeSize.isAccessibilitySize {
            Picker("状态筛选", selection: $selection) {
                ForEach(WorkItemFilter.allCases) { filter in
                    let count = counts.count(for: filter)
                    Text("\(filter.title)（\(count)）").tag(filter)
                }
            }
            .pickerStyle(.menu)
            .accessibilityLabel("按工作项状态筛选")
        } else {
            Picker("状态筛选", selection: $selection) {
                ForEach(WorkItemFilter.allCases) { filter in
                    let count = counts.count(for: filter)
                    Text(count > 0 && filter != .all ? "\(filter.title) \(count)" : filter.title)
                        .tag(filter)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("按工作项状态筛选")
        }
    }
}

struct WorkItemsWorkspaceFilterMenu: View {
    @Binding var selectedWorkspaceJid: String?
    let workspaceJids: [String]
    let workspaceNamesByJid: [String: String]

    var body: some View {
        Menu {
            Button {
                selectedWorkspaceJid = nil
            } label: {
                Label("全部工作区", systemImage: selectedWorkspaceJid == nil ? "checkmark" : "square.stack.3d.up")
            }
            Divider()
            ForEach(workspaceJids, id: \.self) { jid in
                Button {
                    selectedWorkspaceJid = jid
                } label: {
                    Label(
                        workspaceNamesByJid[jid] ?? jid,
                        systemImage: selectedWorkspaceJid == jid ? "checkmark" : "folder"
                    )
                }
            }
        } label: {
            Image(systemName: selectedWorkspaceJid == nil ? "line.3.horizontal.decrease.circle" : "line.3.horizontal.decrease.circle.fill")
        }
        .accessibilityLabel("按工作区筛选工作项")
    }
}

struct WorkItemsEmptyStateView: View {
    let filter: WorkItemFilter
    let searchText: String
    let workspaceName: String?

    var body: some View {
        if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            ContentUnavailableView.search(text: searchText)
        } else {
            let title: String = {
                switch filter {
                case .all: return "暂无工作项"
                case .inProgress: return "暂无进行中的后台任务"
                case .needsMe: return "暂无待你处理的工作项"
                case .ended: return "暂无已结束的工作项"
                }
            }()
            let descriptionText: String = {
                let scopePrefix = workspaceName.map { "工作区「\($0)」中" } ?? ""
                switch filter {
                case .all:
                    return "\(scopePrefix)所有委派后台任务与需要人工确认的工作项会在这里统一呈现。"
                case .inProgress:
                    return "\(scopePrefix)当前没有正在运行或等待中的后台任务。"
                case .needsMe:
                    return "\(scopePrefix)目前没有等待批准、回答或受阻需要介入的任务。"
                case .ended:
                    return "\(scopePrefix)已完成、已停止或已结束的后台任务会保留在这里方便回看。"
                }
            }()
            ContentUnavailableView(
                title,
                systemImage: "checklist",
                description: Text(descriptionText)
            )
        }
    }
}

/// Native task card shared by the automation queue and standalone work-item list.
struct WorkflowTaskCard: View {
    @Environment(\.hcPalette) private var palette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.hcScenePhase) private var scenePhase
    @ScaledMetric(relativeTo: .body) private var iconBoxSize: CGFloat = 22

    let item: WorkItem
    var resolvedWorkspaceName: String? = nil
    var presentation: WorkItemPresentation? = nil

    static func badgeTone(for tone: WorkItemPresentation.Tone) -> HCStatusTone {
        switch tone {
        case .accent: return .accent
        case .warning: return .warning
        case .success: return .success
        case .danger: return .danger
        case .neutral: return .neutral
        }
    }

    private func iconColor(for tone: WorkItemPresentation.Tone) -> Color {
        switch tone {
        case .accent: return palette.accent
        case .warning: return palette.warning
        case .success: return palette.success
        case .danger: return palette.danger
        case .neutral: return palette.textMuted
        }
    }

    var body: some View {
        let presentation = self.presentation ?? WorkItemPolicy.presentation(for: item)
        let missingEvidence = WorkItemPolicy.isMissingEvidence(item)
        let modelTag = WorkItemPolicy.shortModelLabel(model: item.model, effort: item.effort)
        let rawOriginSession = item.originSessionName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let originSessionName = (item.isDelegated && rawOriginSession?.isEmpty == false) ? rawOriginSession : nil
        let rawWorkspaceName = (resolvedWorkspaceName ?? item.workspaceName)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let workspaceName = rawWorkspaceName?.isEmpty == false ? rawWorkspaceName : nil
        let rawUpdatedAt = item.updatedAt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let updatedAt = rawUpdatedAt?.isEmpty == false ? rawUpdatedAt : nil
        let stacked = dynamicTypeSize.isAccessibilitySize
        let headerLayout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 8))

        HStack(alignment: .top, spacing: 10) {
            statusIcon(presentation)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 5) {
                headerLayout {
                    Text(item.title)
                        .hcFont(.meta, weight: .semibold)
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(stacked ? 3 : 2)
                        .multilineTextAlignment(.leading)
                    if !stacked { Spacer(minLength: 4) }
                    HStack(spacing: 4) {
                        if missingEvidence {
                            HCStatusBadge("缺验证", tone: .warning)
                                .fixedSize()
                        }
                        HCStatusBadge(
                            presentation.stageLabel,
                            tone: Self.badgeTone(for: presentation.tone),
                            showDot: presentation.showsActivityDot
                        )
                        .fixedSize()
                    }
                }

                if let preview = presentation.previewText, !preview.isEmpty {
                    Text(preview)
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                }

                if modelTag != nil || originSessionName != nil {
                    let metaLayout = stacked
                        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                        : AnyLayout(HStackLayout(spacing: 6))
                    metaLayout {
                        if let modelTag {
                            Label(modelTag, systemImage: "cpu")
                                .hcFont(.micro, weight: .medium)
                                .foregroundStyle(palette.textSecondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(
                                    Capsule()
                                        .fill(palette.surface)
                                )
                                .lineLimit(1)
                        }
                        if let originSessionName {
                            Label(originSessionName, systemImage: "arrow.turn.down.right")
                                .hcFont(.micro)
                                .foregroundStyle(palette.textMuted)
                                .lineLimit(stacked ? 2 : 1)
                                .truncationMode(.tail)
                        }
                    }
                }

                if workspaceName != nil || updatedAt != nil || item.seq > 0 {
                    Group {
                        if stacked {
                            Text(Self.accessibilityMetaLine(workspaceName: workspaceName, seq: item.seq, updatedAt: updatedAt))
                                .multilineTextAlignment(.leading)
                        } else {
                            HStack(spacing: 8) {
                                if let workspaceName {
                                    Label(workspaceName, systemImage: "square.stack.3d.up")
                                        .lineLimit(1)
                                }
                                if item.seq > 0 {
                                    Text("#\(item.seq)")
                                        .monospacedDigit()
                                }
                                Spacer(minLength: 4)
                                if let updatedAt {
                                    Text(LocalDateTimeFormatter.string(from: updatedAt))
                                        .monospacedDigit()
                                }
                            }
                        }
                    }
                    .font(.caption2)
                    .foregroundStyle(palette.textMuted)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .hcPaperCard(cornerRadius: 14)
    }

    private static func accessibilityMetaLine(workspaceName: String?, seq: Int, updatedAt: String?) -> String {
        var parts: [String] = []
        if let workspaceName { parts.append(workspaceName) }
        if seq > 0 { parts.append("#\(seq)") }
        if let updatedAt { parts.append(LocalDateTimeFormatter.string(from: updatedAt)) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func statusIcon(_ presentation: WorkItemPresentation) -> some View {
        let color = iconColor(for: presentation.tone)
        let animates = presentation.visualState == .working
            && HCAmbientAnimationGate.shouldAnimate(isActive: true, reduceMotion: reduceMotion, scenePhase: scenePhase)
        Image(systemName: presentation.symbolName)
            .hcFont(.body, weight: .semibold)
            .foregroundStyle(color)
            .symbolEffect(.rotate, isActive: animates)
            .frame(width: iconBoxSize, height: iconBoxSize)
    }
}
