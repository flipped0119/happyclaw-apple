import SwiftUI
import HappyClawCore
import HappyClawDesignSystem
import HappyClawDesignTokens
import HappyClawKit

/// Native `.insetGrouped` Automations & Work Items manager with `.searchable`,
/// native segmented `Picker`, `.swipeActions` (Run Now / Pause-Resume), and `HCTaskRows`.
struct AutomationsFeatureView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @State private var segment: Int = 0
    @State private var searchText = ""
    @State private var showCreateAutomation = false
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

    private var filteredWorkItems: [WorkItem] {
        guard !trimmedQuery.isEmpty else { return store.workItems }
        return store.workItems.filter {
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
                        Text("工作项队列 (\(store.workItems.count))").tag(1)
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
                                Button("新建定时自动化") {
                                    HCHaptics.light()
                                    showCreateAutomation = true
                                }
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
                    Button {
                        HCHaptics.light()
                        showCreateAutomation = true
                    } label: {
                        Label("新建定时自动化", systemImage: "plus")
                    }
                    .accessibilityLabel("新建定时自动化")
                    .frame(minWidth: 44, minHeight: 44)
                }
            }
            .sheet(isPresented: $showCreateAutomation) {
                AutomationEditorView().id(store.systemIdentityGeneration)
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
                        // 运行结果是 Agent 的 Markdown 回复，按聊天消息同样的方式渲染。
                        if let text = run.summary ?? run.failure, !text.isEmpty {
                            MarkdownProseText(content: text)
                        } else {
                            Text("暂无结果摘要").foregroundStyle(.secondary)
                        }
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
        .sheet(isPresented: $showEdit) { AutomationEditorView(item: item).id(store.systemIdentityGeneration) }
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
    /// 服务端给的单次运行时间无法解析时的原文；未改时间就保存时原样写回，不静默改成「1 小时后」。
    private let unparsedRunAt: String?
    @State private var draft: AutomationDraft
    @State private var schedulePreset: String
    @State private var kind: String
    @State private var cron: String
    @State private var zone: String
    @State private var minutes: String
    @State private var runAt: Date
    @State private var saving = false
    @State private var localError: String?
    /// 表单打开时（补好默认工作区之后）的内容；与当前内容不同即有未保存的草稿。
    @State private var baseline: AutomationEditorSnapshot?
    @State private var confirmDiscard = false

    private var snapshot: AutomationEditorSnapshot {
        AutomationEditorSnapshot(draft: draft, schedulePreset: schedulePreset, kind: kind, cron: cron, zone: zone, minutes: minutes, runAt: runAt)
    }

    private var hasUnsavedChanges: Bool {
        guard let baseline else { return false }
        return baseline != snapshot
    }

    nonisolated static func parseRunAt(_ raw: String?) -> Date? {
        guard let raw, !raw.isEmpty else { return nil }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: raw) { return date }
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        return standard.date(from: raw)
    }

    init(item: AutomationItem? = nil) {
        self.item = item
        unparsedRunAt = AutomationRunAtValue.unparsedOriginal(item?.schedule?.runAt)
        _draft = State(initialValue: item.map(AutomationDraft.init) ?? AutomationDraft())
        _kind = State(initialValue: item?.schedule?.kind ?? "cron")
        _schedulePreset = State(initialValue: item == nil ? "cron_daily_9" : "advanced")
        _cron = State(initialValue: item?.schedule?.cronExpr ?? "0 9 * * *")
        _zone = State(initialValue: item?.schedule?.timezone ?? TimeZone.current.identifier)
        _minutes = State(initialValue: String((item?.schedule?.intervalMs ?? 3_600_000) / 60_000))
        _runAt = State(initialValue: Self.parseRunAt(item?.schedule?.runAt) ?? Date().addingTimeInterval(3600))
    }
    var body: some View {
        NavigationStack {
            Form {
                DomainLoadErrorRow(keys: ["automationAction"])
                if let localError { Text(localError).foregroundStyle(.red) }
                Section("基本信息") {
                    TextField("任务名称（如：每日晨间简报）", text: $draft.name)
                    Picker("工作区", selection: $draft.workspaceJid) {
                        Text("请选择").tag("")
                        ForEach(store.workspaces.filter { $0.readOnly != true }) { Text($0.name).tag($0.jid) }
                    }.disabled(item != nil)
                    if draft.prompt != nil {
                        TextField("执行指令（每次运行发给 Agent 的提示词）", text: Binding(get: { draft.prompt ?? "" }, set: { draft.prompt = $0 }), axis: .vertical).lineLimit(4...12)
                    } else { Text("脚本任务：保留现有脚本，仅编辑计划与通知设置。") }
                }
                Section("触发计划") {
                    Picker("计划频率", selection: $schedulePreset) {
                        Text("每天 09:00").tag("cron_daily_9")
                        Text("每 30 分钟").tag("interval_30m")
                        Text("每小时").tag("interval_60m")
                        Text("自定义 Cron").tag("cron_custom")
                        Text("更多计划选项").tag("advanced")
                    }
                    if schedulePreset == "cron_custom" {
                        TextField("5 段 Cron（如 0 9 * * 1-5）", text: $cron)
                    }
                    if schedulePreset == "advanced" {
                        Picker("调度类型", selection: $kind) {
                            Text("Cron").tag("cron"); Text("固定间隔").tag("interval"); Text("单次").tag("once"); Text("手动").tag("manual")
                        }
                        if kind == "cron" {
                            TextField("五段 Cron 表达式", text: $cron)
                            TextField("IANA 时区", text: $zone)
                        } else if kind == "interval" { TextField("间隔（分钟，至少 1）", text: $minutes) }
                        else if kind == "once" {
                            DatePicker("运行时间", selection: $runAt, in: Date()...)
                            if let unparsedRunAt, runAt == baseline?.runAt {
                                Text("无法识别原运行时间「\(unparsedRunAt)」，不改时间直接保存会原样保留。")
                                    .font(.footnote).foregroundStyle(.orange)
                            }
                        }
                    }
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
            }.hcGroupedFormStyle().disabled(saving)
            .navigationTitle(item == nil ? "新建定时任务" : "编辑定时任务")
            .toolbar {
                HCSheetClose {
                    if hasUnsavedChanges { confirmDiscard = true } else { dismiss() }
                }
                HCSheetConfirm(saving ? "保存中…" : "保存", disabled: saving) {
                    var value = draft
                    switch schedulePreset {
                    case "cron_daily_9": kind = "cron"; cron = "0 9 * * *"
                    case "interval_30m": kind = "interval"; minutes = "30"
                    case "interval_60m": kind = "interval"; minutes = "60"
                    case "cron_custom": kind = "cron"
                    default: break
                    }
                    let interval = Int(minutes).flatMap { $0 > 0 && $0 <= Int.max / 60_000 ? $0 * 60_000 : nil }
                    value.schedule = AutomationSchedule(kind: kind, cronExpr: kind == "cron" ? cron : nil,
                        intervalMs: kind == "interval" ? interval : nil, runAt: kind == "once" ? AutomationRunAtValue.serialize(runAt, unparsedOriginal: unparsedRunAt, untouched: runAt == baseline?.runAt) : nil,
                        timezone: kind == "cron" ? zone : nil)
                    localError = value.validationError()
                    guard localError == nil else { return }
                    saving = true
                    let generation = store.loginGeneration
                    Task {
                        let saved = await store.saveAutomation(value, editing: item)
                        guard store.isCurrentGeneration(generation) else { return }
                        saving = false
                        if saved { dismiss() }
                    }
                }
            }
            .onAppear {
                if draft.workspaceJid.isEmpty { draft.workspaceJid = store.selectedWorkspaceJid ?? store.workspaces.first?.jid ?? "" }
                if baseline == nil { baseline = snapshot }
            }
            .confirmationDialog(item == nil ? "放弃新建的定时任务？" : "放弃未保存的修改？", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("放弃", role: .destructive) { dismiss() }
                Button("继续编辑", role: .cancel) {}
            } message: { Text("已填写的内容不会保存。") }
        }
        // 有草稿时下滑不能直接关掉表单，要经关闭按钮确认。
        .interactiveDismissDisabled(hasUnsavedChanges || saving)
        .presentationDetents([.medium, .large])
        .hcAdaptiveSheetFrame(minWidth: 460, idealWidth: 540, minHeight: 480, idealHeight: 640)
    }
}

/// 定时任务表单的可编辑内容，用来判断关闭时是否有未保存的草稿。
struct AutomationEditorSnapshot: Equatable {
    var draft: AutomationDraft
    var schedulePreset: String
    var kind: String
    var cron: String
    var zone: String
    var minutes: String
    var runAt: Date
}

/// 单次计划 `runAt` 的读写。服务端（Node）存的是 `toISOString()`，带毫秒：
/// `2026-12-07T10:00:00.000Z`。
enum AutomationRunAtValue {
    /// 非空、但带不带毫秒都解析不了的原文；能解析或为空时为 nil。
    static func unparsedOriginal(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty, AutomationEditorView.parseRunAt(raw) == nil else { return nil }
        return raw
    }

    /// 写回服务端的值：用户没动过时间且原值无法解析时原样返回，其余按带毫秒的 UTC ISO 8601 输出，
    /// 与服务端的格式一致，未修改的值往返后逐字相同。
    static func serialize(_ date: Date, unparsedOriginal: String?, untouched: Bool) -> String {
        if untouched, let unparsedOriginal { return unparsedOriginal }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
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
