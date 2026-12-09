import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Native `.insetGrouped` Automations & Work Items manager with `.searchable`,
/// native segmented `Picker`, `.swipeActions` (Run Now / Pause-Resume), and `HCTaskRows`.
struct AutomationsFeatureView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    @Environment(\.hcPalette) private var palette
    @State private var segment: Int = 0
    @State private var searchText = ""
    private var trimmedQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private var filteredAutomations: [AutomationItem] {
        guard !trimmedQuery.isEmpty else { return store.automations }
        return store.automations.filter {
            $0.name.lowercased().contains(trimmedQuery)
                || ($0.prompt?.lowercased().contains(trimmedQuery) ?? false)
        }
    }

    private var workItems: [WorkItem] { scene.accountSession?.workItemsStore.items ?? [] }

    private var filteredWorkItems: [WorkItem] {
        guard !trimmedQuery.isEmpty else { return workItems }
        return workItems.filter {
            $0.title.lowercased().contains(trimmedQuery)
                || ($0.summary?.lowercased().contains(trimmedQuery) ?? false)
                || ($0.workspaceName?.lowercased().contains(trimmedQuery) ?? false)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                DomainLoadErrorRow(keys: ["automations", "workItems", "automationAction"])
                Section {
                    Picker("视图", selection: $segment) {
                        Text("定时自动化 (\(store.automations.count))").tag(0)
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
                                NavigationLink { AutomationDetailView(original: item) } label: { automationRow(item) }
                            }
                        }
                    }
                } else {
                    if filteredWorkItems.isEmpty {
                        if !trimmedQuery.isEmpty {
                            ContentUnavailableView.search(text: searchText)
                                .listRowBackground(Color.clear)
                        } else {
                            ContentUnavailableView(
                                "暂无待处理工作项",
                                systemImage: "checklist",
                                description: Text("需要人工确认或正在后台运行的跨会话工作项会在这里汇总。")
                            )
                            .listRowBackground(Color.clear)
                        }
                    } else {
                        Section("后台与待确认工作项") {
                            ForEach(Array(filteredWorkItems.enumerated()), id: \.element.id) { index, item in
                                NavigationLink { WorkItemDetailView(original: item) } label: { WorkflowTaskCard(item: item, step: index + 1) }
                            .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                            .listRowBackground(Color.clear)
                            }

                        }
                    }
                }
            }
            .hcGroupedListStyle()
            .searchable(text: $searchText, prompt: segment == 0 ? "搜索自动化名称或指令" : "搜索工作项标题或工作区")
            .navigationTitle("自动化")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    OpenInWebButton(title: "新建定时自动化", route: .automations, systemImage: "plus")
                }
            }
            .task {
                await store.loadAutomationsAndWorkItemsIfNeeded()
            }
            .refreshable {
                await store.loadAutomationsAndWorkItemsIfNeeded(force: true)
            }
            .sensoryFeedback(.selection, trigger: segment)
        }
    }

    private func automationRow(_ item: AutomationItem) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                Text(item.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                HCStatusBadge(
                    item.isActive ? "运行中" : "已暂停",
                    tone: item.isActive ? .success : .warning,
                    showDot: true
                )
            }

            if let prompt = item.prompt, !prompt.isEmpty {
                Text(prompt)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            HStack(spacing: 8) {
                Label(item.schedule?.displaySummary ?? "计划任务", systemImage: "calendar.badge.clock")
                if item.silentWhenIdle {
                    Text("· 安静模式")
                        .foregroundStyle(palette.accent)
                }
                Spacer()
                if let next = item.nextRunAt {
                    Text(LocalDateTimeFormatter.string(from: next))
                        .monospacedDigit()
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button {
                Task { await store.runAutomationNow(item) }
            } label: {
                Label("立即运行", systemImage: "play.fill")
            }
            .tint(palette.accent)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button {
                Task { await store.toggleAutomation(item) }
            } label: {
                Label(item.isActive ? "暂停" : "恢复", systemImage: item.isActive ? "pause.fill" : "play.circle")
            }
            .tint(item.isActive ? .orange : palette.success)
        }
        .contextMenu {
            Button {
                Task { await store.runAutomationNow(item) }
            } label: {
                Label("立即运行一次", systemImage: "play.fill")
            }
            Button {
                Task { await store.toggleAutomation(item) }
            } label: {
                Label(item.isActive ? "暂停自动化" : "恢复自动化", systemImage: item.isActive ? "pause.circle" : "play.circle")
            }
        }
    }

    private func workItemRow(_ item: WorkItem) -> some View {
        let (label, tone): (String, HCStatusTone) = {
            switch item.status {
            case "waiting_human": return ("等待确认", .warning)
            case "running": return ("执行中", .accent)
            case "completed": return ("已完成", .success)
            case "failed": return ("异常", .danger)
            default: return (item.status, .neutral)
            }
        }()

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(item.title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                HCStatusBadge(label, tone: tone, showDot: true)
            }
            if let summary = item.summary, !summary.isEmpty {
                Text(summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            HStack {
                if let ws = item.workspaceName {
                    Label(ws, systemImage: "square.stack.3d.up")
                }
                Spacer()
                if let updated = item.updatedAt {
                    Text(LocalDateTimeFormatter.string(from: updated))
                        .monospacedDigit()
                }
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
    }
}

struct AutomationDetailView: View {
    @Environment(AppStore.self) private var store
    @Environment(SceneSession.self) private var scene
    let original: AutomationItem
    @State private var pendingCancel: AutomationRunRecord?
    private var item: AutomationItem { store.automations.first { $0.id == original.id } ?? original }

    var body: some View {
        List {
            DomainLoadErrorRow(keys: ["automationAction", "runs-" + item.id])
            Section("定时任务") {
                Text(item.prompt ?? "").textSelection(.enabled)
                LabeledContent("调度", value: item.schedule?.displaySummary ?? "手动运行")
                LabeledContent("安静模式", value: item.silentWhenIdle ? "开启" : "关闭")
                Button("立即运行并刷新记录", systemImage: "play.fill") { Task { await store.runAutomationNow(item) } }.frame(minHeight: 44)
                Button(item.isActive ? "暂停任务" : "恢复任务") { Task { await store.toggleAutomation(item) } }.frame(minHeight: 44)
            }.disabled(store.workflowBusyKeys.contains("automationAction"))
            Section {
                OpenInWebButton(title: "在 Web 中编辑", route: .automation(id: item.id), systemImage: "square.and.pencil")
            } footer: {
                Text("定时任务的编辑和删除在 HappyClaw Web 中完成。")
            }
            Section("最近运行记录") {
                let runs = store.automationRunsById[item.id] ?? []
                if runs.isEmpty { Text("暂无运行记录").foregroundStyle(.secondary) }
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
                if runs.contains(where: { $0.isFailure && $0.readAt == nil }) {
                    Button("将失败记录标为已读", systemImage: "checkmark") { Task { await store.markAutomationFailuresRead(id: item.id) } }.frame(minHeight: 44)
                }
                Button("刷新运行记录", systemImage: "arrow.clockwise") { Task { await store.loadAutomationRuns(id: item.id) } }.frame(minHeight: 44)
            }
        }
        .navigationTitle(item.name)
        .task(id: item.id) { await store.loadAutomationRuns(id: item.id) }
        .refreshable { await store.loadAutomationRuns(id: item.id) }
        .confirmationDialog("取消本次运行？", isPresented: Binding(get: { pendingCancel != nil }, set: { if !$0 { pendingCancel = nil } }), titleVisibility: .visible) {
            Button("取消运行", role: .destructive) {
                if let run = pendingCancel { pendingCancel = nil; Task { await store.cancelAutomationRun(id: item.id, run: run) } }
            }
        }
    }
}

extension AutomationRunRecord {
    var statusLabel: String {
        switch status {
        case "running": return "执行中"
        case "queued": return "排队中"
        // 服务端的 success 只表示这一轮跑完了；结果本身（例如审阅结论是「拦截」）在摘要里，
        // 写成「成功」会被误读为结论通过。
        case "success", "succeeded", "completed": return "已完成"
        case "failed": return "失败"
        case "cancelled": return "已取消"
        case "interrupted": return "已中断"
        case "missed": return "错过运行"
        case "skipped": return "已跳过"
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
