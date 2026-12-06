import SwiftUI
import HappyClawKit

struct UsageRecordsView: View {
    @Environment(AppStore.self) private var store
    @State private var query = UsageQuery()
    @State private var applied = UsageQuery()
    @State private var filters: HCJSON = .null
    @State private var records: [UsageRecord] = []
    @State private var page = 0
    @State private var totalPages = 0
    @State private var total = 0
    var body: some View {
        List {
            ManagementError(key: "usageRecords")
            Section("筛选") {
                Picker("最近天数", selection: $query.days) { Text("7 天").tag(7); Text("30 天").tag(30); Text("90 天").tag(90); Text("365 天").tag(365) }
                TextField("开始日期 YYYY-MM-DD（可选）", text: $query.from)
                TextField("结束日期 YYYY-MM-DD（可选）", text: $query.to)
                filterPicker("模型", key: "models", value: $query.model)
                filterPicker("智能体", key: "agents", value: $query.agentId)
                filterPicker("工作区", key: "workspaces", value: $query.groupFolder)
                filterPicker("来源", key: "sources", value: $query.source)
                if store.currentUser?.role == "admin" { TextField("用户 ID（留空查看全部）", text: $query.userId) }
                else { Text("仅显示当前账号的用量").font(.caption) }
                Button("应用筛选") { Task { await load(reset: true) } }.frame(minHeight: 44).disabled(store.workflowBusyKeys.contains("usageRecords"))
            }
            Section("用量明细（共 \(total) 条）") {
                if records.isEmpty { Text("此筛选条件下暂无用量记录") }
                ForEach(Array(records.enumerated()), id: \.offset) { _, record in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(record.model).font(.headline)
                        Text("\(record.createdAt) · \(record.groupFolder) · \(record.source)").font(.caption)
                        Text("输入 \(record.inputTokens) / 输出 \(record.outputTokens) / 推理 \(record.reasoningTokens)").font(.caption)
                        Text("缓存读取 \(record.cacheReadTokens) / 写入 \(record.cacheCreationTokens)").font(.caption)
                        Text("服务商估算 $\(record.providerEstimatedCostUSD, specifier: "%.6f") · 计费 $\(record.billedCostUSD, specifier: "%.6f")").font(.caption)
                    }
                }
                if page < totalPages { Button("加载更多明细") { Task { await load(reset: false) } }.frame(minHeight: 44).disabled(store.workflowBusyKeys.contains("usageRecords")) }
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
        let requested = reset ? query : applied
        let next = reset ? 1 : page + 1
        if let result = await store.managementValue(key: "usageRecords", operation: { try await client.usageRecords(query: requested, page: next) }) {
            records = reset ? result.records : records + result.records
            page = result.page; totalPages = result.totalPages; total = result.total; applied = requested
            if reset, let value = await store.managementValue(key: "usageRecords", operation: { try await client.usageFilters(query: requested) }) { filters = value }
        }
    }
}
