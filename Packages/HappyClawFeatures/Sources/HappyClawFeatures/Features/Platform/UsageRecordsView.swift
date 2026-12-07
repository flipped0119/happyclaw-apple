import SwiftUI
import HappyClawKit
import HappyClawDesignSystem

struct UsageRecordsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.hcPalette) private var palette
    @State private var query = UsageQuery()
    @State private var applied = UsageQuery()
    @State private var filters: HCJSON = .null
    @State private var records: [UsageRecord] = []
    @State private var page = 0
    @State private var totalPages = 0
    @State private var total = 0
    /// 最近一次筛选是否失败；失败时不再展示上一组结果和条数。
    @State private var loadFailed = false
    @State private var usesDateRange = false
    @State private var fromDate = Calendar.current.date(byAdding: .day, value: -6, to: Date()) ?? Date()
    @State private var toDate = Date()

    private var dateRangeError: String? {
        usesDateRange ? UsageDateRange.validationError(from: fromDate, to: toDate) : nil
    }

    var body: some View {
        List {
            Section("筛选") {
                Picker("最近天数", selection: $query.days) { Text("7 天").tag(7); Text("30 天").tag(30); Text("90 天").tag(90); Text("365 天").tag(365) }
                    .disabled(usesDateRange)
                Toggle("指定日期范围", isOn: $usesDateRange)
                if usesDateRange {
                    // 日期选择器自带常驻标签和无障碍名称，也不会产生格式错误的日期。
                    DatePicker("开始日期", selection: $fromDate, displayedComponents: .date)
                    DatePicker("结束日期", selection: $toDate, displayedComponents: .date)
                    if let dateRangeError {
                        Text(dateRangeError)
                            .font(.caption)
                            .foregroundStyle(palette.danger)
                            .accessibilityLabel("日期范围有误：" + dateRangeError)
                    }
                }
                filterPicker("模型", key: "models", value: $query.model)
                filterPicker("智能体", key: "agents", value: $query.agentId)
                filterPicker("工作区", key: "workspaces", value: $query.groupFolder)
                filterPicker("来源", key: "sources", value: $query.source)
                if store.currentUser?.role == "admin" { TextField("用户 ID（留空查看全部）", text: $query.userId) }
                else { Text("仅显示当前账号的用量").font(.caption) }
                Button("应用筛选") { Task { await load(reset: true) } }.frame(minHeight: 44)
                    .disabled(store.workflowBusyKeys.contains("usageRecords") || dateRangeError != nil)
                // 错误紧跟在「应用筛选」下面，不用滚回页面顶部才看得到。
                ManagementError(key: "usageRecords")
            }
            Section(loadFailed ? "用量明细" : "用量明细（共 \(total) 条）") {
                if loadFailed { Text("筛选失败，请按上面的提示调整后重试").foregroundStyle(.secondary) }
                else if records.isEmpty { Text("此筛选条件下暂无用量记录") }
                ForEach(Array(records.enumerated()), id: \.offset) { _, record in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(record.model).font(.headline)
                        Text("\(record.createdAt) · \(record.groupFolder) · \(record.source)").font(.caption)
                        Text("输入 \(record.inputTokens) / 输出 \(record.outputTokens) / 推理 \(record.reasoningTokens)").font(.caption)
                        Text("缓存读取 \(record.cacheReadTokens) / 写入 \(record.cacheCreationTokens)").font(.caption)
                        Text("服务商估算 $\(record.providerEstimatedCostUSD, specifier: "%.6f") · 计费 $\(record.billedCostUSD, specifier: "%.6f")").font(.caption)
                    }
                }
                if !loadFailed && page < totalPages { Button("加载更多明细") { Task { await load(reset: false) } }.frame(minHeight: 44).disabled(store.workflowBusyKeys.contains("usageRecords")) }
            }
        }.navigationTitle("用量明细").task { await load(reset: true) }
    }
    private func filterPicker(_ title: String, key: String, value: Binding<String>) -> some View {
        Picker(title, selection: value) {
            Text("全部").tag("")
            if !value.wrappedValue.isEmpty && !filters[key].array.contains(where: { $0["key"].string == value.wrappedValue }) { Text(value.wrappedValue).tag(value.wrappedValue) }
            ForEach(filters[key].array, id: \.self) { item in Text(item["name"].string).tag(item["key"].string) }
        }
    }
    private func load(reset: Bool) async {
        guard !store.isDemoMode, let client = store.apiClient else { store.domainErrors["usageRecords"] = "Demo 中没有真实用量明细，请连接服务器"; return }
        var requested = reset ? query : applied
        if reset {
            if usesDateRange {
                if let error = dateRangeError { store.domainErrors["usageRecords"] = error; return }
                requested.from = UsageDateRange.string(from: fromDate)
                requested.to = UsageDateRange.string(from: toDate)
            } else {
                requested.from = ""; requested.to = ""
            }
        }
        let next = reset ? 1 : page + 1
        if let result = await store.managementValue(key: "usageRecords", operation: { try await client.usageRecords(query: requested, page: next) }) {
            records = reset ? result.records : records + result.records
            page = result.page; totalPages = result.totalPages; total = result.total; applied = requested
            loadFailed = false
            if reset, let value = await store.managementValue(key: "usageRecords", operation: { try await client.usageFilters(query: requested) }) { filters = value }
        } else if reset {
            // 旧结果属于上一组筛选条件，继续显示「共 N 条」会让人以为新筛选生效了。
            records = []; page = 0; totalPages = 0; total = 0
            loadFailed = true
        }
    }
}

/// 用量明细的日期范围：与服务端 `/api/usage/records` 的校验一致（同时给出、起止有序、不超过 365 天）。
enum UsageDateRange {
    static let maxDays = 365

    static func validationError(from: Date, to: Date, calendar: Calendar = .current) -> String? {
        let start = calendar.startOfDay(for: from), end = calendar.startOfDay(for: to)
        if start > end { return "开始日期不能晚于结束日期" }
        let days = (calendar.dateComponents([.day], from: start, to: end).day ?? 0) + 1
        if days > maxDays { return "日期范围不能超过 \(maxDays) 天" }
        return nil
    }

    static func string(from date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
