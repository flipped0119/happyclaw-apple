import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawKit

struct AutomationsFeatureView: View {
    @Environment(AppStore.self) private var store
    @State private var segment = 0
    @State private var query = ""
    @State private var showCreate = false
    @State private var selected: AutomationItem?

    var body: some View {
        NavigationStack {
            List {
                DomainLoadErrorRow(keys: ["automations", "workItems", "automationAction"])
                Picker("任务类型", selection: $segment) {
                    Text("定时任务").tag(0)
                    Text("工作项").tag(1)
                }.pickerStyle(.segmented)
                if segment == 0 {
                    if store.automations.isEmpty {
                        ContentUnavailableView {
                            Label("暂无定时任务", systemImage: "calendar.badge.clock")
                        } description: { Text("按计划自动执行提示词，并在这里查看运行结果。") } actions: {
                            Button("新建定时任务") { showCreate = true }.buttonStyle(.borderedProminent).frame(minHeight: 44)
                        }
                    }
                    ForEach(store.automations.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || ($0.prompt?.localizedCaseInsensitiveContains(query) ?? false) }) { item in
                        NavigationLink { AutomationDetailView(original: item) } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Text(item.name).font(.headline)
                                    Spacer()
                                    Text(item.isActive ? "已启用" : "已暂停").font(.caption).foregroundStyle(.secondary)
                                }
                                Text(item.prompt ?? "").font(.caption).lineLimit(2).foregroundStyle(.secondary)
                                Text(item.schedule?.displaySummary ?? "手动运行").font(.caption)
                                if let next = item.nextRunAt { Text("下次：" + LocalDateTimeFormatter.string(from: next)).font(.caption2).foregroundStyle(.secondary) }
                            }.padding(.vertical, 4)
                        }
                        .swipeActions(edge: .leading) {
                            Button("立即运行", systemImage: "play") {
                                selected = item
                                Task { await store.runAutomationNow(item) }
                            }.tint(.green)
                        }
                        .swipeActions(edge: .trailing) {
                            Button(item.isActive ? "暂停" : "恢复", systemImage: item.isActive ? "pause" : "play") {
                                Task { await store.toggleAutomation(item) }
                            }.tint(.orange)
                        }
                    }
                } else {
                    if store.workItems.isEmpty { ContentUnavailableView("暂无待处理工作项", systemImage: "checklist") }
                    ForEach(store.workItems.filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }) { item in
                        NavigationLink { WorkItemDetailView(original: item) } label: { WorkItemSummaryRow(item: item) }
                    }
                }
            }
            .navigationTitle("自动化")
            .searchable(text: $query, prompt: "搜索任务")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("新建定时任务", systemImage: "plus") { showCreate = true }
                        .labelStyle(.iconOnly).frame(minWidth: 44, minHeight: 44)
                }
            }
            .sheet(isPresented: $showCreate) { AutomationEditorView() }
            .sheet(item: $selected) { item in NavigationStack { AutomationDetailView(original: item).toolbar { HCSheetClose { selected = nil } } } }
            .task { await store.loadAutomationsAndWorkItemsIfNeeded() }
            .refreshable { await store.loadAutomationsAndWorkItemsIfNeeded(force: true) }
        }
    }
}

struct AutomationDetailView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let original: AutomationItem
    @State private var showEdit = false
    @State private var confirmDelete = false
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
                Button("编辑定时任务", systemImage: "pencil") { showEdit = true }.frame(minHeight: 44)
                Button("删除定时任务", systemImage: "trash", role: .destructive) { confirmDelete = true }.frame(minHeight: 44)
            }.disabled(store.workflowBusyKeys.contains("automationAction"))
            Section("最近运行记录") {
                let runs = store.automationRunsById[item.id] ?? []
                if runs.isEmpty { Text("暂无运行记录").foregroundStyle(.secondary) }
                ForEach(runs) { run in
                    DisclosureGroup {
                        Text(run.summary ?? run.failure ?? "暂无结果摘要").textSelection(.enabled)
                        if let failure = run.failure, failure != run.summary { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
                        if let key = run.sessionJid {
                            Button("打开运行会话", systemImage: "bubble.left") { Task { await store.openInboxSession(key) } }.frame(minHeight: 44)
                        }
                        if run.isRunning {
                            Button("取消本次运行", role: .destructive) { pendingCancel = run }.frame(minHeight: 44)
                        }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(run.statusLabel).font(.subheadline.weight(.medium))
                            if let date = run.startedAt { Text(LocalDateTimeFormatter.string(from: date)).font(.caption).foregroundStyle(.secondary) }
                            Text(run.summary ?? run.failure ?? "等待运行结果").font(.caption).lineLimit(2).foregroundStyle(.secondary)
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
        .sheet(isPresented: $showEdit) { AutomationEditorView(item: item) }
        .confirmationDialog("删除「\(item.name)」？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除任务，保留会话", role: .destructive) { Task { if await store.deleteAutomation(item) { dismiss() } } }
        } message: { Text("将停止未来调度，已有会话会保留。") }
        .confirmationDialog("取消本次运行？", isPresented: Binding(get: { pendingCancel != nil }, set: { if !$0 { pendingCancel = nil } }), titleVisibility: .visible) {
            Button("取消运行", role: .destructive) {
                if let run = pendingCancel { pendingCancel = nil; Task { await store.cancelAutomationRun(id: item.id, run: run) } }
            }
        }
    }
}

struct AutomationEditorView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let item: AutomationItem?
    @State private var draft: AutomationDraft
    @State private var kind: String
    @State private var cron: String
    @State private var zone: String
    @State private var minutes: String
    @State private var runAt: Date
    @State private var saving = false
    @State private var localError: String?

    init(item: AutomationItem? = nil) {
        self.item = item
        _draft = State(initialValue: item.map(AutomationDraft.init) ?? AutomationDraft())
        _kind = State(initialValue: item?.schedule?.kind ?? "interval")
        _cron = State(initialValue: item?.schedule?.cronExpr ?? "0 9 * * *")
        _zone = State(initialValue: item?.schedule?.timezone ?? TimeZone.current.identifier)
        _minutes = State(initialValue: String((item?.schedule?.intervalMs ?? 3_600_000) / 60_000))
        _runAt = State(initialValue: item?.schedule?.runAt.flatMap { ISO8601DateFormatter().date(from: $0) } ?? Date().addingTimeInterval(3600))
    }
    var body: some View {
        NavigationStack {
            Form {
                DomainLoadErrorRow(keys: ["automationAction"])
                if let localError { Text(localError).foregroundStyle(.red) }
                TextField("名称", text: $draft.name)
                Picker("工作区", selection: $draft.workspaceJid) {
                    Text("请选择").tag("")
                    ForEach(store.workspaces.filter { $0.readOnly != true }) { Text($0.name).tag($0.jid) }
                }.disabled(item != nil)
                if draft.prompt != nil {
                    TextField("提示词", text: Binding(get: { draft.prompt ?? "" }, set: { draft.prompt = $0 }), axis: .vertical).lineLimit(4...12)
                } else { Text("脚本任务：保留现有脚本，仅编辑计划与通知设置。") }
                Section("调度") {
                    Picker("调度类型", selection: $kind) {
                        Text("Cron").tag("cron"); Text("固定间隔").tag("interval"); Text("单次").tag("once"); Text("手动").tag("manual")
                    }
                    if kind == "cron" {
                        TextField("五段 Cron 表达式", text: $cron)
                        TextField("IANA 时区", text: $zone)
                    } else if kind == "interval" { TextField("间隔（分钟，至少 1）", text: $minutes) }
                    else if kind == "once" { DatePicker("运行时间", selection: $runAt, in: Date()...) }
                }
                Section("高级选项") {
                    Picker("运行会话", selection: $draft.sessionMode) {
                        Text("每次新建").tag("fresh"); Text("复用会话").tag("persistent")
                        if draft.sessionMode == "bound" { Text("保留已绑定会话").tag("bound") }
                    }
                    Toggle("安静模式（无事时不通知）", isOn: $draft.silentWhenIdle)
                    TextField("停止条件（可选）", text: Binding(get: { draft.stopWhen ?? "" }, set: { draft.stopWhen = $0.isEmpty ? nil : $0 }), axis: .vertical)
                    TextField("结束时间 ISO 8601（可选）", text: Binding(get: { draft.endAt ?? "" }, set: { draft.endAt = $0.isEmpty ? nil : $0 }))
                }
            }.disabled(saving)
            .navigationTitle(item == nil ? "新建定时任务" : "编辑定时任务")
            .toolbar {
                HCSheetClose { dismiss() }
                HCSheetConfirm(saving ? "保存中…" : "保存", disabled: saving) {
                    var value = draft
                    let interval = Int(minutes).flatMap { $0 > 0 && $0 <= Int.max / 60_000 ? $0 * 60_000 : nil }
                    value.schedule = AutomationSchedule(kind: kind, cronExpr: kind == "cron" ? cron : nil,
                        intervalMs: kind == "interval" ? interval : nil, runAt: kind == "once" ? ISO8601DateFormatter().string(from: runAt) : nil,
                        timezone: kind == "cron" ? zone : nil)
                    localError = value.validationError()
                    guard localError == nil else { return }
                    saving = true
                    Task { let saved = await store.saveAutomation(value, editing: item); saving = false; if saved { dismiss() } }
                }
            }
            .onAppear { if draft.workspaceJid.isEmpty { draft.workspaceJid = store.selectedWorkspaceJid ?? store.workspaces.first?.jid ?? "" } }
        }
    }
}

extension AutomationRunRecord {
    var statusLabel: String {
        switch status {
        case "running": return "执行中"
        case "queued": return "排队中"
        case "success", "succeeded", "completed": return "成功"
        case "failed": return "失败"
        case "cancelled": return "已取消"
        case "interrupted": return "已中断"
        case "missed": return "错过运行"
        case "skipped": return "已跳过"
        default: return status
        }
    }
}
