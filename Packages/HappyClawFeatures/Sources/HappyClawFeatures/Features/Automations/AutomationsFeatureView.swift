import SwiftUI
import HappyClawChatUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Native `.insetGrouped` Automations & Work Items manager with `.searchable`,
/// native segmented `Picker`, `.swipeActions` (Run Now / Pause-Resume), and `WorkflowTaskCard`.
struct AutomationsFeatureView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    // Kept in `SceneSession` so switching sections keeps them (#300).
    @Environment(\.hcSidebarTransientState) private var shellTransientState
    private var segment: Int { scene.automationsSegment }
    private var workItemFilter: WorkItemFilter { scene.automationsWorkItemFilter }
    private var selectedWorkspaceJid: String? { scene.automationsWorkspaceJid }
    @State private var fallbackSearchText = ""
    private var searchText: String {
        get { shellTransientState?.automationsSearchText ?? fallbackSearchText }
        nonmutating set {
            if let shellTransientState {
                shellTransientState.automationsSearchText = newValue
            } else {
                fallbackSearchText = newValue
            }
        }
    }
    private var searchTextBinding: Binding<String> {
        Binding(
            get: { searchText },
            set: { searchText = $0 }
        )
    }
    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var account: AccountSession? {
        guard let account = scene.accountSession, !account.isClosed else { return nil }
        return account
    }

    private var filteredAutomations: [AutomationItem] {
        let items = account?.automationsStore.items ?? []
        guard !trimmedQuery.isEmpty else { return items }
        return items.filter {
            $0.name.lowercased().contains(trimmedQuery)
                || ($0.prompt?.lowercased().contains(trimmedQuery) ?? false)
        }
    }

    private var multiWorkspaceJids: [String] {
        store.workspaces
            .filter { $0.workMode == "multi" }
            .map(\.jid)
            .sorted()
    }

    var body: some View {
        @Bindable var bindableScene = scene
        let activeAccount = account
        let automations = activeAccount?.automationsStore
        let wsErrors = (activeAccount?.workItemsStore.workspaceErrors ?? [:]).sorted { $0.key < $1.key }
        let isLoadingWorkItems = activeAccount?.workItemsStore.isLoadingAllWorkspaces ?? false
        let wsNames = Dictionary(store.workspaces.map { ($0.jid, $0.name) }, uniquingKeysWith: { _, latest in latest })
        let workItems = activeAccount?.workItemsStore.allItems ?? []
        let availableWorkItemWorkspaces = WorkItemPolicy.availableWorkspaceJids(in: workItems, knownWorkspaces: store.workspaces)
        let workItemFilterCounts = WorkItemPolicy.counts(in: workItems, workspaceJid: selectedWorkspaceJid)
        let filteredWorkItems = WorkItemPolicy.filter(
            workItems,
            by: workItemFilter,
            workspaceJid: selectedWorkspaceJid,
            query: searchText,
            workspaceNamesByJid: wsNames
        )
        NavigationStack(path: $bindableScene.automationsPath) {
            List {
                AutomationErrorRows(messages: [automations?.overviewError, automations?.actionError].compactMap { $0 })
                DomainLoadErrorRow(keys: [PlatformDomainKey.workItems])
                if segment == 1 {
                    ForEach(wsErrors, id: \.key) { jid, message in
                        Label("\(wsNames[jid] ?? jid)：\(message)", systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Section {
                    Picker("视图", selection: $bindableScene.automationsSegment) {
                        Text("定时自动化 (\(automations?.items.count ?? 0))").tag(0)
                        Text("工作项队列 (\(workItems.count))").tag(1)
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }

                if segment == 0 {
                    if filteredAutomations.isEmpty {
                        if !trimmedQuery.isEmpty {
                            ContentUnavailableView.search(text: searchText)
                                .listRowBackground(Color.clear)
                        } else {
                            ContentUnavailableView {
                                Label("暂无定时自动化", systemImage: "bolt.badge.clock")
                            } description: {
                                Text("创建按 Cron 或固定间隔自动执行的任务。")
                            } actions: {
                                OpenInWebButton(title: "在 Web 中新建定时自动化", route: .automations, systemImage: "plus")
                                    .buttonStyle(.borderedProminent)
                                .tint(palette.accent)
                            }
                            .listRowBackground(Color.clear)
                        }
                    } else {
                        Section("计划任务") {
                            ForEach(filteredAutomations) { item in
                                NavigationLink(value: HCAutomationDetailRoute.automation(id: item.id)) {
                                    automationRow(item, account: activeAccount)
                                }
                            }
                        }
                    }
                } else {
                    Section {
                        if dynamicTypeSize.isAccessibilitySize {
                            WorkItemFilterPicker(selection: $bindableScene.automationsWorkItemFilter, counts: workItemFilterCounts)
                        } else {
                            WorkItemFilterPicker(selection: $bindableScene.automationsWorkItemFilter, counts: workItemFilterCounts)
                                .listRowBackground(Color.clear)
                                .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                        }
                    }

                    if isLoadingWorkItems && workItems.isEmpty {
                        ProgressView("正在加载后台任务…")
                    } else if filteredWorkItems.isEmpty {
                        WorkItemsEmptyStateView(
                            filter: workItemFilter,
                            searchText: searchText,
                            workspaceName: selectedWorkspaceJid.flatMap { wsNames[$0] }
                        )
                        .listRowBackground(Color.clear)
                    } else if workItemFilter == .all {
                        let digest = WorkItemPolicy.digest(for: filteredWorkItems)
                        ForEach(digest.sections) { section in
                            Section(workItemsDigestSectionTitle(section: section, workspaceNamesByJid: wsNames)) {
                                ForEach(section.items) { item in
                                    NavigationLink(value: HCAutomationDetailRoute.workItem(id: item.id)) {
                                        WorkflowTaskCard(
                                            item: item,
                                            resolvedWorkspaceName: item.workspaceName ?? item.workspaceJid.flatMap { wsNames[$0] },
                                            presentation: activeAccount?.workItemsStore.presentation(for: item)
                                        )
                                    }
                                    .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                                    .listRowBackground(Color.clear)
                                }
                            }
                        }
                    } else {
                        Section(workItemsSectionTitle(count: filteredWorkItems.count, workspaceNamesByJid: wsNames)) {
                            ForEach(filteredWorkItems) { item in
                                NavigationLink(value: HCAutomationDetailRoute.workItem(id: item.id)) {
                                    WorkflowTaskCard(
                                        item: item,
                                        resolvedWorkspaceName: item.workspaceName ?? item.workspaceJid.flatMap { wsNames[$0] },
                                        presentation: activeAccount?.workItemsStore.presentation(for: item)
                                    )
                                }
                                .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                                .listRowBackground(Color.clear)
                            }
                        }
                    }
                }
            }
            .hcGroupedListStyle()
            .hcReadableDetailMargins()
            .navigationDestination(for: HCAutomationDetailRoute.self) { route in
                switch route {
                case let .automation(id):
                    if let activeAccount,
                       let item = activeAccount.automationsStore.items.first(where: { $0.id == id }) {
                        AutomationDetailView(original: item, account: activeAccount)
                    } else {
                        ContentUnavailableView("未找到该自动化", systemImage: "bolt.badge.clock")
                    }
                case let .workItem(id):
                    if let item = activeAccount?.workItemsStore.detailsByID[id]
                        ?? activeAccount?.workItemsStore.item(id: id) {
                        WorkItemDetailView(original: item)
                    } else {
                        ContentUnavailableView("未找到该工作项", systemImage: "checklist")
                    }
                }
            }
            .searchable(text: searchTextBinding, prompt: segment == 0 ? "搜索自动化名称或指令" : "搜索工作项标题、摘要或工作区")
            .navigationTitle("自动化")
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    if segment == 1 && (availableWorkItemWorkspaces.count > 1 || selectedWorkspaceJid != nil) {
                        WorkItemsWorkspaceFilterMenu(
                            selectedWorkspaceJid: $bindableScene.automationsWorkspaceJid,
                            workspaceJids: availableWorkItemWorkspaces,
                            workspaceNamesByJid: wsNames
                        )
                    }
                    OpenInWebButton(title: "新建定时自动化", route: .automations, systemImage: "plus")
                }
            }
            .task(id: activeAccount?.id) { await activeAccount?.loadAutomationTab() }
            .onChange(of: multiWorkspaceJids) { oldJids, newJids in
                guard !newJids.isEmpty, oldJids != newJids, let activeAccount else { return }
                Task { await activeAccount.loadAllWorkspaceWorkItems() }
            }
            .refreshable { await activeAccount?.loadAutomationTab(force: true) }
            .onChange(of: segment) { _, _ in HCHaptics.selection() }
            .onChange(of: workItemFilter) { _, _ in HCHaptics.selection() }
            .onChange(of: selectedWorkspaceJid) { _, _ in HCHaptics.selection() }
        }
    }

    private func workItemsDigestSectionTitle(section: WorkDigestSection, workspaceNamesByJid: [String: String]) -> String {
        let base = "\(section.bucket.title)（\(section.items.count)）"
        if let jid = selectedWorkspaceJid {
            let wsName = workspaceNamesByJid[jid] ?? jid
            return "\(wsName) · \(base)"
        }
        return base
    }

    private func workItemsSectionTitle(count: Int, workspaceNamesByJid: [String: String]) -> String {
        let base = workItemFilter.title
        if let jid = selectedWorkspaceJid {
            let wsName = workspaceNamesByJid[jid] ?? jid
            return "\(wsName) · \(base)（\(count)）"
        }
        return "\(base)（\(count)）"
    }

    /// "运行中" read as "executing right now"; an enabled schedule is waiting for its next run.
    nonisolated static func statusLabel(isActive: Bool) -> String {
        isActive ? "已启用" : "已暂停"
    }

    nonisolated static func metaLine(_ item: AutomationItem) -> String {
        var parts = [item.schedule?.displaySummary ?? "计划任务"]
        if item.silentWhenIdle { parts.append("安静模式") }
        if let next = item.nextRunAt { parts.append("下次 \(LocalDateTimeFormatter.string(from: next))") }
        return parts.joined(separator: " · ")
    }

    private func automationRow(_ item: AutomationItem, account: AccountSession?) -> some View {
        let stacked = dynamicTypeSize.isAccessibilitySize
        let headerLayout = stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 8))
        return VStack(alignment: .leading, spacing: 6) {
            // At accessibility sizes the status moves under the name, which was cut to two characters.
            headerLayout {
                Text(item.name)
                    .hcFont(.meta, weight: .semibold)
                    .lineLimit(stacked ? 3 : 1)
                if !stacked { Spacer(minLength: 0) }
                HCStatusBadge(
                    Self.statusLabel(isActive: item.isActive),
                    tone: item.isActive ? .success : .warning,
                    showDot: true
                )
            }

            if let prompt = item.prompt, !prompt.isEmpty {
                Text(prompt)
                    .hcFont(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            // Schedule, quiet mode and next run as one wrapping line at accessibility sizes; three
            // side-by-side views split into narrow ragged columns there.
            Group {
                if stacked {
                    Text(Self.metaLine(item))
                } else {
                    HStack(spacing: 8) {
                        Label(item.schedule?.displaySummary ?? "计划任务", systemImage: "calendar.badge.clock")
                        if item.silentWhenIdle {
                            Text("· 安静模式")
                                .foregroundStyle(palette.accent)
                        }
                        Spacer(minLength: 0)
                        if let next = item.nextRunAt {
                            Text(LocalDateTimeFormatter.string(from: next))
                                .monospacedDigit()
                        }
                    }
                }
            }
            .hcFont(.micro, weight: .regular)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                Task { await account?.runAutomationNow(item) }
            } label: {
                Label("立即运行", systemImage: "play.fill")
            }
            .tint(palette.accent)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                Task { await account?.toggleAutomation(item) }
            } label: {
                Label(item.isActive ? "暂停" : "恢复", systemImage: item.isActive ? "pause.fill" : "play.circle")
            }
            .tint(item.isActive ? palette.warning : palette.success)
        }
        .contextMenu {
            Button {
                Task { await account?.runAutomationNow(item) }
            } label: {
                Label("立即运行一次", systemImage: "play.fill")
            }
            Button {
                Task { await account?.toggleAutomation(item) }
            } label: {
                Label(item.isActive ? "暂停自动化" : "恢复自动化", systemImage: item.isActive ? "pause.circle" : "play.circle")
            }
        }
    }
}

struct AutomationDetailView: View {
    @Environment(SceneSession.self) private var scene
    let original: AutomationItem
    private let issuingAccount: AccountSession
    @State private var pendingCancel: AutomationRunRecord?

    init(original: AutomationItem, account: AccountSession) {
        self.original = original
        self.issuingAccount = account
    }

    private var account: AccountSession? {
        scene.accountSession === issuingAccount && !issuingAccount.isClosed ? issuingAccount : nil
    }
    private var item: AutomationItem { account?.automationsStore.items.first { $0.id == original.id } ?? original }

    var body: some View {
        if account == nil {
            ContentUnavailableView("当前账号已切换", systemImage: "bolt.badge.clock")
        } else {
            detail
        }
    }

    private var detail: some View {
        let ledger = account?.automationsStore
        return List {
            AutomationErrorRows(messages: [ledger?.actionError, ledger?.runErrors[item.id]].compactMap { $0 })
            Section("定时任务") {
                Text(item.prompt ?? "").textSelection(.enabled)
                LabeledContent("调度", value: item.schedule?.displaySummary ?? "手动运行")
                LabeledContent("安静模式", value: item.silentWhenIdle ? "开启" : "关闭")
                Button("立即运行并刷新记录", systemImage: "play.fill") { Task { await account?.runAutomationNow(item) } }.frame(minHeight: 44)
                Button(item.isActive ? "暂停任务" : "恢复任务") { Task { await account?.toggleAutomation(item) } }.frame(minHeight: 44)
            }.disabled(ledger?.isActing != false)
            Section {
                OpenInWebButton(title: "在 Web 中编辑", route: .automation(id: item.id), systemImage: "square.and.pencil")
            } footer: {
                Text("定时任务的编辑和删除在 HappyClaw Web 中完成。")
            }
            Section("最近运行记录") {
                let runs = ledger?.runsByID[item.id] ?? []
                if runs.isEmpty {
                    if ledger?.isLoadingRuns(id: item.id) == true { ProgressView("正在加载记录…") }
                    else { Text("暂无运行记录").foregroundStyle(.secondary) }
                }
                ForEach(runs) { run in
                    DisclosureGroup {
                        // 运行结果是 Agent 的 Markdown 回复，按聊天消息同样的方式渲染。
                        if let text = run.summary ?? run.failure, !text.isEmpty {
                            MarkdownProseText(content: text)
                        } else {
                            Text("暂无结果摘要").foregroundStyle(.secondary)
                        }
                        if let failure = run.failure, failure != run.summary { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
                        if let key = run.sessionJid {
                            Button("打开运行会话", systemImage: "bubble.left") { Task { await scene.openInboxSession(key) } }.frame(minHeight: 44)
                        }
                        if run.isRunning {
                            Button("取消本次运行", role: .destructive) { pendingCancel = run }.frame(minHeight: 44)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(run.statusLabel).font(.subheadline.weight(.medium))
                            if let date = run.startedAt { Text(LocalDateTimeFormatter.string(from: date)).font(.caption).foregroundStyle(.secondary) }
                            Text(run.previewText).font(.caption).lineLimit(2).foregroundStyle(.secondary)
                        }.padding(.vertical, 4)
                    }
                }
                let unreadFailureIDs = runs.filter { $0.isFailure && $0.readAt == nil }.map(\.id)
                if !unreadFailureIDs.isEmpty {
                    Button("将失败记录标为已读", systemImage: "checkmark") {
                        Task { await account?.markAutomationFailuresRead(id: item.id, runIDs: unreadFailureIDs) }
                    }.frame(minHeight: 44)
                }
                Button("刷新运行记录", systemImage: "arrow.clockwise") { Task { await account?.loadAutomationRuns(id: item.id) } }.frame(minHeight: 44)
            }
        }
        .hcReadableDetailMargins()
        .navigationTitle(item.name)
        .task(id: item.id) { await account?.loadAutomationRuns(id: item.id) }
        .refreshable { await account?.loadAutomationRuns(id: item.id) }
        .confirmationDialog("取消本次运行？", isPresented: Binding(get: { pendingCancel != nil }, set: { if !$0 { pendingCancel = nil } }), titleVisibility: .visible) {
            Button("取消运行", role: .destructive) {
                if let run = pendingCancel { pendingCancel = nil; Task { await account?.cancelAutomationRun(id: item.id, run: run) } }
            }
        }
    }
}

struct AutomationErrorRows: View {
    let messages: [String]

    var body: some View {
        ForEach(Array(messages.enumerated()), id: \.offset) { _, message in
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

extension AutomationRunRecord {
    var statusLabel: String {
        switch status {
        case "accepted": return "已受理"
        case "running": return "执行中"
        case "queued": return "排队中"
        case "unconfirmed", "delivery_unknown": return "状态未确认"
        // 服务端的 success 只表示这一轮跑完了；结果本身（例如审阅结论是「拦截」）在摘要里，
        // 写成「成功」会被误读为结论通过。
        case "success", "succeeded", "completed": return "已完成"
        case "failed": return "失败"
        case "cancelled": return "已取消"
        case "interrupted": return "已中断"
        case "missed": return "错过运行"
        case "skipped", "owner_skipped": return "已跳过"
        default: return status
        }
    }

    /// 列表里的一两行预览：去掉 Markdown 标记，避免显示 `**`、`#` 等原始符号。
    var previewText: String {
        guard let raw = summary ?? failure, !raw.isEmpty else { return "等待运行结果" }
        let plain = InlineMarkdown.plainPreview(raw)
        return plain.isEmpty ? raw : plain
    }
}
