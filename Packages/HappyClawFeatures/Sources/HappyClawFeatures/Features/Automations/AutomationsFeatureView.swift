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
    @State private var newAutoName = ""
    @State private var newAutoPrompt = ""
    @State private var newAutoSchedulePreset = "cron_daily_9"
    @State private var newAutoCustomCron = "0 9 * * *"
    @State private var newAutoSilentWhenIdle = true
    @State private var isCreatingAutomation = false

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
                                automationRow(item)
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
                            HCTaskRows(
                                filteredWorkItems.enumerated().map { idx, item in
                                    let status: HCTaskItem.Status = {
                                        switch item.status {
                                        case "running": return .running(step: idx + 1)
                                        case "completed": return .completed
                                        case "failed": return .failed
                                        default: return .pending(step: idx + 1)
                                        }
                                    }()
                                    var details: [HCTaskItem.Detail] = []
                                    if let ws = item.workspaceName, !ws.isEmpty {
                                        details.append(.init("所属工作区", meta: ws))
                                    }
                                    if let updated = item.updatedAt, !updated.isEmpty {
                                        details.append(.init("更新时间", meta: LocalDateTimeFormatter.string(from: updated)))
                                    }
                                    return HCTaskItem(
                                        id: item.id,
                                        title: item.title,
                                        subtitle: item.summary,
                                        badge: item.status == "waiting_human" ? "等待确认" : nil,
                                        status: status,
                                        details: details
                                    )
                                }
                            )
                            .listRowInsets(EdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12))
                            .listRowBackground(Color.clear)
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
                }
            }
            .sheet(isPresented: $showCreateAutomation) {
                NavigationStack {
                    Form {
                        Section("基本信息") {
                            TextField("任务名称（如：每日晨间简报）", text: $newAutoName)
                            TextField("执行指令（每次运行发给 Agent 的提示词）", text: $newAutoPrompt, axis: .vertical)
                                .lineLimit(3 ... 6)
                        }
                        Section("触发计划") {
                            Picker("计划频率", selection: $newAutoSchedulePreset) {
                                Text("每天 09:00").tag("cron_daily_9")
                                Text("每 30 分钟").tag("interval_30m")
                                Text("每小时").tag("interval_60m")
                                Text("自定义 Cron").tag("cron_custom")
                            }
                            if newAutoSchedulePreset == "cron_custom" {
                                TextField("5 段 Cron（如 0 9 * * 1-5）", text: $newAutoCustomCron)
                                    #if os(iOS)
                                    .textInputAutocapitalization(.never)
                                    #endif
                                    .autocorrectionDisabled()
                            }
                            Toggle("安静模式（无异常不打扰）", isOn: $newAutoSilentWhenIdle)
                        }
                    }
                    .navigationTitle("新建定时自动化")
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .toolbar {
                        HCSheetClose { showCreateAutomation = false }
                        let trimmedName = newAutoName.trimmingCharacters(in: .whitespacesAndNewlines)
                        let trimmedPrompt = newAutoPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
                        let trimmedCron = newAutoCustomCron.trimmingCharacters(in: .whitespacesAndNewlines)
                        let validCustomCron = newAutoSchedulePreset != "cron_custom"
                            || trimmedCron.split(whereSeparator: \.isWhitespace).count == 5
                        HCSheetConfirm(
                            "创建",
                            disabled: trimmedName.isEmpty
                                || trimmedPrompt.isEmpty
                                || !validCustomCron
                                || isCreatingAutomation
                        ) {
                            let name = trimmedName
                            let prompt = trimmedPrompt
                            let preset = newAutoSchedulePreset
                            let customCron = trimmedCron
                            let silent = newAutoSilentWhenIdle
                            Task {
                                isCreatingAutomation = true
                                let (kind, cron, intervalMs): (String, String?, Int?) = {
                                    switch preset {
                                    case "interval_30m": return ("interval", nil, 30 * 60 * 1000)
                                    case "interval_60m": return ("interval", nil, 60 * 60 * 1000)
                                    case "cron_custom": return ("cron", customCron, nil)
                                    default: return ("cron", "0 9 * * *", nil)
                                    }
                                }()
                                let ok = await store.createAutomation(
                                    name: name,
                                    prompt: prompt,
                                    scheduleKind: kind,
                                    cronExpr: cron,
                                    intervalMs: intervalMs,
                                    silentWhenIdle: silent
                                )
                                isCreatingAutomation = false
                                if ok {
                                    newAutoName = ""
                                    newAutoPrompt = ""
                                    showCreateAutomation = false
                                }
                            }
                        }
                    }
                }
                .presentationDetents([.medium, .large])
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
